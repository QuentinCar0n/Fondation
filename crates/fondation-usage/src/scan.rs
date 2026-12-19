//! Page /usage : statistiques d'utilisation agrégées.
//! - Fondation : threads, messages, runs, lignes modifiées (tirés de la base locale).
//! - Agents (option "Also show my usage stats") : tokens et coût estimé lus dans les
//!   journaux Claude Code (`~/.claude/projects/**/*.jsonl`) et Codex
//!   (`$CODEX_HOME/sessions/**/*.jsonl`, `archived_sessions`), en lecture seule, avec cache.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::UNIX_EPOCH;

use fondation_protocol::{Project, ThreadSummary};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use fondation_store::{FondationStore, StoreError};

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct TokenCounts {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    /// Coût estimé en USD (grille publique par famille de modèle, approximative).
    pub cost_usd: f64,
    /// Tokens de raisonnement, déjà comptés dans `output_tokens` (T3 `reasoningTokens`).
    #[serde(default)]
    pub reasoning_tokens: u64,
    /// Part du coût faite en mode rapide / ultra-rapide, et surcoût de ces modes (T3 `fastCostUsd`,
    /// `ultrafastCostUsd`, `speedPremiumUsd`).
    #[serde(default)]
    pub fast_cost_usd: f64,
    #[serde(default)]
    pub ultrafast_cost_usd: f64,
    #[serde(default)]
    pub speed_premium_usd: f64,
    /// Tokens (entrée, sortie, cache lu, cache écrit) des messages fast puis ultrafast, pour le prix.
    #[serde(skip)]
    pub speed_tokens: [[u64; 4]; 2],
}

/// Multiplicateur de prix des modes rapides (Claude fast mode : 6x le tarif standard).
pub const SPEED_MULTIPLIERS: [f64; 2] = [6.0, 12.0];

/// Vitesse d'un message de journal : `usage.speed`, `speed` ou `message.speed` = fast | ultrafast.
pub fn speed_index(line: &Value) -> Option<usize> {
    let s = line
        .pointer("/message/usage/speed")
        .or_else(|| line.get("speed"))
        .or_else(|| line.pointer("/message/speed"))
        .and_then(Value::as_str)?;
    match s.to_ascii_lowercase().as_str() {
        "fast" => Some(0),
        "ultrafast" => Some(1),
        _ => None,
    }
}

impl TokenCounts {
    fn add(&mut self, o: &TokenCounts) {
        self.input_tokens += o.input_tokens;
        self.output_tokens += o.output_tokens;
        self.cache_read_tokens += o.cache_read_tokens;
        self.cache_write_tokens += o.cache_write_tokens;
        self.cost_usd += o.cost_usd;
        self.reasoning_tokens += o.reasoning_tokens;
        self.fast_cost_usd += o.fast_cost_usd;
        self.ultrafast_cost_usd += o.ultrafast_cost_usd;
        self.speed_premium_usd += o.speed_premium_usd;
        for k in 0..2 {
            for j in 0..4 {
                self.speed_tokens[k][j] += o.speed_tokens[k][j];
            }
        }
    }

    /// Prix aux tarifs `r` : les tokens des modes rapides coûtent `SPEED_MULTIPLIERS` fois plus.
    pub fn price(&mut self, r: (f64, f64, f64, f64)) {
        let base = cost_with(r, self);
        let mut fast = [0.0f64; 2];
        for (k, st) in self.speed_tokens.iter().enumerate().take(2) {
            let part = TokenCounts {
                input_tokens: st[0],
                output_tokens: st[1],
                cache_read_tokens: st[2],
                cache_write_tokens: st[3],
                ..Default::default()
            };
            fast[k] = cost_with(r, &part);
        }
        self.fast_cost_usd = fast[0] * SPEED_MULTIPLIERS[0];
        self.ultrafast_cost_usd = fast[1] * SPEED_MULTIPLIERS[1];
        self.speed_premium_usd =
            fast[0] * (SPEED_MULTIPLIERS[0] - 1.0) + fast[1] * (SPEED_MULTIPLIERS[1] - 1.0);
        self.cost_usd = base + self.speed_premium_usd;
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageTotals {
    pub threads: u64,
    pub messages: u64,
    pub runs: u64,
    pub lines_added: u64,
    pub lines_removed: u64,
    #[serde(flatten)]
    pub tokens: TokenCounts,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct DayUsage {
    /// "AAAA-MM-JJ" (UTC)
    pub day: String,
    pub messages: u64,
    pub runs: u64,
    #[serde(flatten)]
    pub tokens: TokenCounts,
    /// Part de chaque agent ("claude", "codex") dans les tokens du jour (graphique empilé de T3).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub sources: BTreeMap<String, SourceAmount>,
}

/// Coût et tokens d'un agent sur une période.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct SourceAmount {
    pub cost_usd: f64,
    pub total_tokens: u64,
}

impl SourceAmount {
    fn add(&mut self, t: &TokenCounts) {
        self.cost_usd += t.cost_usd;
        self.total_tokens +=
            t.input_tokens + t.output_tokens + t.cache_read_tokens + t.cache_write_tokens;
    }
}

fn merge_sources(into: &mut BTreeMap<String, SourceAmount>, from: BTreeMap<String, SourceAmount>) {
    for (k, v) in from {
        let e = into.entry(k).or_default();
        e.cost_usd += v.cost_usd;
        e.total_tokens += v.total_tokens;
    }
}

/// Une heure UTC ("AAAA-MM-JJTHH"), pour la vue "Past 24h" (graphique et ventilation horaires).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct HourUsage {
    pub hour: String,
    pub messages: u64,
    #[serde(flatten)]
    pub tokens: TokenCounts,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub sources: BTreeMap<String, SourceAmount>,
}

/// Prix personnalisé d'un modèle (USD par million de tokens), ou renvoi vers un autre modèle.
/// Les champs absents gardent le prix automatique.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ModelPrice {
    pub model_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub map_to: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_read: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_write: Option<f64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ModelUsage {
    /// "fondation" (threads de l'app), "claude" (journaux Claude Code) ou "codex" (sessions Codex)
    pub source: String,
    pub provider: String,
    pub model: String,
    pub threads: u64,
    pub messages: u64,
    #[serde(flatten)]
    pub tokens: TokenCounts,
    /// Prix appliqués (entrée, sortie, lecture cache, écriture cache), USD / million de tokens.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rates: Option<[f64; 4]>,
    /// "automatic", "custom" ou "unpriced".
    #[serde(default)]
    pub price_source: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ProjectUsage {
    pub project_id: String,
    pub name: String,
    pub threads: u64,
    pub messages: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct AgentScanInfo {
    pub files_scanned: u64,
    pub files_cached: u64,
    pub bytes_scanned: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageReport {
    pub since_ms: i64,
    pub since_day: String,
    pub totals: UsageTotals,
    pub by_day: Vec<DayUsage>,
    #[serde(default)]
    pub by_hour: Vec<HourUsage>,
    pub by_model: Vec<ModelUsage>,
    pub by_project: Vec<ProjectUsage>,
    /// Conversations (Fondation threads) of the period from the usage ledger, deleted ones
    /// included ("Deleted conversation").
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub by_thread: Vec<ThreadUsage>,
    pub agent_scan: Option<AgentScanInfo>,
    /// Rapport servi depuis le cache de la page Usage : heure de calcul (ms epoch).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub generated_at_ms: Option<i64>,
    /// Une mise à jour tourne en arrière-plan : le client peut redemander dans un instant.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub refreshing: bool,
    /// Aucun rapport encore : premier balayage en cours (voir `progress`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pending: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<ScanProgress>,
    /// Décalage du fuseau du client (minutes à l'est d'UTC) : `by_day` et `since_day` sont des
    /// jours locaux. Les heures (`by_hour`) restent en UTC ; le client les affiche en local.
    #[serde(default, skip_serializing_if = "is_zero_i32")]
    pub tz_offset_min: i32,
    /// Ledger tokens per turn, for `apply_ledger_tokens` (not sent to clients).
    #[serde(skip)]
    pub ledger_tokens: Vec<LedgerTokens>,
}

fn is_zero_i32(v: &i32) -> bool {
    *v == 0
}

/// Jour civil local "AAAA-MM-JJ" pour un fuseau à `offset_min` minutes d'UTC.
pub fn local_day_from_ms(ms: i64, offset_min: i32) -> String {
    day_from_ms(ms + i64::from(offset_min) * 60_000)
}

/// Millisecondes epoch du début d'une heure UTC "AAAA-MM-JJTHH" (inverse de `hour_from_ms`).
pub fn hour_key_ms(hour: &str) -> Option<i64> {
    let y: i64 = hour.get(0..4)?.parse().ok()?;
    let m: i64 = hour.get(5..7)?.parse().ok()?;
    let d: i64 = hour.get(8..10)?.parse().ok()?;
    let h: i64 = hour.get(11..13)?.parse().ok()?;
    // Jours depuis l'epoch d'une date civile (Howard Hinnant, days_from_civil).
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = if m > 2 { m - 3 } else { m + 9 };
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(days * 86_400_000 + h * 3_600_000)
}

/// Heure UTC "AAAA-MM-JJTHH" depuis des millisecondes epoch.
pub fn hour_from_ms(ms: i64) -> String {
    format!(
        "{}T{:02}",
        day_from_ms(ms),
        ms.rem_euclid(86_400_000) / 3_600_000
    )
}

/// Jour civil UTC "AAAA-MM-JJ" depuis des millisecondes epoch (algorithme de Howard Hinnant).
pub fn day_from_ms(ms: i64) -> String {
    let days = ms.div_euclid(86_400_000);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!("{y:04}-{m:02}-{d:02}")
}

/// Prix USD par million de tokens (entrée, sortie, lecture cache, écriture cache). Estimation.
pub fn price_per_mtok(model: &str) -> (f64, f64, f64, f64) {
    let m = model.to_ascii_lowercase();
    // Modèles du moteur natif des bots : identifiant exact, avant les familles. Un voisin
    // (`claude-opus-5-5-fast`, `gpt-6.3-astra-pro`) garde le prix de sa famille ou aucun.
    if let Some(r) = native_rates(&m) {
        r
    } else if m.contains("opus") {
        let legacy = m.contains("claude-3") || m.contains("opus-4-1") || m.contains("opus-4-2025");
        if legacy {
            (15.0, 75.0, 1.5, 18.75)
        } else {
            (5.0, 25.0, 0.5, 6.25)
        }
    } else if m.contains("sonnet") {
        (3.0, 15.0, 0.3, 3.75)
    } else if m.contains("haiku") {
        if m.contains("3-5") || m.contains("3.5") {
            (0.8, 4.0, 0.08, 1.0)
        } else {
            (1.0, 5.0, 0.1, 1.25)
        }
    } else if m.starts_with("grok-") {
        // Un Grok hors catalogue n'a pas de prix (jamais la table OpenAI).
        (0.0, 0.0, 0.0, 0.0)
    } else {
        openai_price(&m).unwrap_or((0.0, 0.0, 0.0, 0.0))
    }
}

/// Tarifs publics OpenAI des modèles Codex (USD par million de tokens). L'écriture du cache
/// n'a pas de surcoût chez OpenAI : même prix que l'entrée.
fn openai_price(m: &str) -> Option<(f64, f64, f64, f64)> {
    let r = |i: f64, o: f64, cr: f64| Some((i, o, cr, i));
    if !m.starts_with("gpt-")
        && !m.starts_with("o3")
        && !m.starts_with("o4")
        && !m.contains("codex")
    {
        return None;
    }
    if m.contains("nano") {
        r(0.05, 0.4, 0.005)
    } else if m.contains("mini") {
        r(0.25, 2.0, 0.025)
    } else if m.starts_with("gpt-5.2")
        || m.starts_with("gpt-5.3")
        || m.starts_with("gpt-5.4")
        || m.starts_with("gpt-5.5")
    {
        r(1.75, 14.0, 0.175)
    } else if m.starts_with("gpt-5") || m.contains("codex") {
        r(1.25, 10.0, 0.125)
    } else if m.starts_with("gpt-4.1") || m.starts_with("o3") {
        r(2.0, 8.0, 0.5)
    } else if m.starts_with("o4") {
        r(1.1, 4.4, 0.275)
    } else {
        None
    }
}

/// Prix USD par million de tokens : entrée, sortie, lecture cache, écriture cache.
type Rates = (f64, f64, f64, f64);

/// Prix des modèles du moteur natif des bots (USD par million de tokens : entrée, sortie,
/// lecture cache, écriture cache), vérifiés le 16 décembre 2026 sur les pages publiques :
/// platform.claude.com/docs/en/about-claude/pricing, docs.grok.com/docs/models et
/// developers.openai.com/api/docs/pricing. xAI et OpenAI ne facturent pas l'écriture du cache :
/// la colonne reprend l'entrée et n'est pas utilisée pour eux. Ce sont les prix de base ; les
/// paliers longs sont dans [`native_long_context`].
const NATIVE_PRICES: [(&str, Rates); 8] = [
    ("claude-opus-5-5", (4.0, 20.0, 0.2, 5.0)),
    ("claude-sonnet-5-5", (2.0, 10.0, 0.1, 2.5)),
    ("claude-haiku-5-5", (0.1, 0.5, 0.01, 0.125)),
    ("grok-4.7", (2.0, 6.0, 0.5, 2.0)),
    ("grok-4.3", (1.25, 2.5, 0.2, 1.25)),
    ("gpt-6.2-sol", (2.0, 10.0, 0.1, 2.0)),
    ("gpt-6.3-astra", (8.0, 40.0, 0.4, 8.0)),
    ("gpt-6.1-terra", (1.0, 5.0, 0.05, 1.0)),
];

/// Palier de prix long d'un modèle : quand le prompt d'une requête (entrée, lecture et écriture
/// du cache comprises) dépasse `threshold_tokens`, chaque prix de la requête entière est
/// multiplié. Les fournisseurs facturent ainsi, requête par requête.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct LongContextTier {
    /// Le palier s'applique quand le prompt compte plus que ce nombre de tokens.
    pub threshold_tokens: u64,
    pub input_multiplier: f64,
    pub output_multiplier: f64,
    /// Multiplicateur du cache lu ; `None` reprend celui de l'entrée.
    pub cache_read_multiplier: Option<f64>,
    /// Multiplicateur du cache écrit ; `None` reprend celui de l'entrée.
    pub cache_write_multiplier: Option<f64>,
}

impl LongContextTier {
    /// Vrai quand le palier s'applique à un prompt de `prompt_tokens` tokens.
    pub fn applies(&self, prompt_tokens: u64) -> bool {
        prompt_tokens > self.threshold_tokens
    }

    /// Multiplicateurs (entrée, sortie, cache lu, cache écrit).
    pub fn multipliers(&self) -> (f64, f64, f64, f64) {
        (
            self.input_multiplier,
            self.output_multiplier,
            self.cache_read_multiplier.unwrap_or(self.input_multiplier),
            self.cache_write_multiplier.unwrap_or(self.input_multiplier),
        )
    }
}

/// xAI (docs.grok.com/docs/models, lu le 16 décembre 2026) : une requête dont le prompt atteint
/// 200 000 tokens paie le double sur tous ses tokens (entrée, cache, sortie). « Atteint » :
/// le seuil est donc 199 999.
const XAI_TIER: LongContextTier = LongContextTier {
    threshold_tokens: 199_999,
    input_multiplier: 2.0,
    output_multiplier: 2.0,
    cache_read_multiplier: Some(2.0),
    cache_write_multiplier: None,
};

/// Claude Haiku 5.5 (platform.claude.com/docs/en/about-claude/pricing, lu le 16 décembre 2026) :
/// prompt de plus de 100 000 tokens (cache compris), tous les prix x5 (0,50 / 2,50 / 0,05 /
/// 0,625 au lieu de 0,10 / 0,50 / 0,01 / 0,125). Opus 5.5 et Sonnet 5.5 n'ont pas de palier.
const HAIKU_5_5_TIER: LongContextTier = LongContextTier {
    threshold_tokens: 100_000,
    input_multiplier: 5.0,
    output_multiplier: 5.0,
    cache_read_multiplier: Some(5.0),
    cache_write_multiplier: Some(5.0),
};

/// GPT-6 (developers.openai.com/api/docs/pricing, lu le 16 décembre 2026) : au-delà de 272 000
/// tokens d'entrée, entrée et cache x2, sortie x1,5, sur toute la requête. OpenAI ne facture
/// pas l'écriture du cache.
const GPT_6_TIER: LongContextTier = LongContextTier {
    threshold_tokens: 272_000,
    input_multiplier: 2.0,
    output_multiplier: 1.5,
    cache_read_multiplier: Some(2.0),
    cache_write_multiplier: None,
};

/// Palier long de chaque modèle du catalogue natif qui en a un (identifiant exact).
const NATIVE_TIERS: [(&str, LongContextTier); 6] = [
    ("claude-haiku-5-5", HAIKU_5_5_TIER),
    ("grok-4.7", XAI_TIER),
    ("grok-4.3", XAI_TIER),
    ("gpt-6.2-sol", GPT_6_TIER),
    ("gpt-6.3-astra", GPT_6_TIER),
    ("gpt-6.1-terra", GPT_6_TIER),
];

fn native_rates(model: &str) -> Option<Rates> {
    NATIVE_PRICES
        .iter()
        .find(|(id, _)| *id == model)
        .map(|(_, r)| *r)
}

/// Prix d'un modèle du moteur natif, par identifiant exact (`==`, casse comprise), sans repli
/// par famille ni d'un fournisseur à l'autre. `None` pour tout autre modèle : le tour est
/// refusé. Les pages d'usage gardent [`price_per_mtok`] et son estimation par famille.
pub fn native_model_price(model: &str) -> Option<ModelPrice> {
    let (i, o, cr, cw) = native_rates(model)?;
    Some(ModelPrice {
        model_id: model.to_string(),
        map_to: None,
        input: Some(i),
        output: Some(o),
        cache_read: Some(cr),
        cache_write: Some(cw),
    })
}

/// Prix d'un modèle du moteur natif après les renvois et surcharges de l'utilisateur.
#[derive(Debug, Clone, PartialEq)]
pub struct NativePrice {
    /// Prix appliqués (les quatre en `Some`) ; `model_id` est le modèle demandé.
    pub price: ModelPrice,
    /// Identifiant du catalogue atteint par les renvois (le modèle demandé s'il n'y en a pas).
    pub resolved_model: String,
    /// Palier long de la ligne résolue : `native_long_context(resolved_model)`.
    pub long_context: Option<LongContextTier>,
}

/// [`native_model_price`] avec les prix personnalisés (`load_model_prices`), comparés eux aussi
/// par identifiant exact. Un renvoi (`map_to`, 8 sauts au plus, sans boucle) doit aboutir à un
/// modèle du catalogue, sinon `None` : des prix seuls ne rendent pas un modèle inconnu connu.
/// Le palier long est le plus strict des identifiants traversés (`grok-9` renvoyé vers
/// `grok-4.7` prend celui de `grok-4.7`, Haiku renvoyé vers Sonnet garde le sien) ; une ligne de
/// l'utilisateur n'en porte pas et ne retire donc jamais celui du catalogue.
/// Un prix personnalisé nul, négatif ou non fini est ignoré (le prix du catalogue reste), pour
/// qu'une surcharge ne désactive jamais le plafond de coût.
pub fn native_model_price_with(model: &str, overrides: &[ModelPrice]) -> Option<NativePrice> {
    let mut target = model;
    let mut row = None;
    let mut hops = 0;
    let mut tier = native_long_context(model);
    while let Some(p) = overrides.iter().find(|p| p.model_id == target) {
        match p
            .map_to
            .as_deref()
            .filter(|m| !m.is_empty() && *m != target)
        {
            Some(next) => {
                hops += 1;
                if hops > 8 {
                    return None;
                }
                target = next;
                tier = stricter_tier(tier, native_long_context(target));
            }
            None => {
                row = Some(p);
                break;
            }
        }
    }
    let mut price = native_model_price(target)?;
    price.model_id = model.to_string();
    if let Some(p) = row {
        let pick = |custom: Option<f64>, base: Option<f64>| {
            custom.filter(|v| v.is_finite() && *v > 0.0).or(base)
        };
        price.input = pick(p.input, price.input);
        price.output = pick(p.output, price.output);
        price.cache_read = pick(p.cache_read, price.cache_read);
        price.cache_write = pick(p.cache_write, price.cache_write);
    }
    Some(NativePrice {
        price,
        resolved_model: target.to_string(),
        long_context: tier,
    })
}

/// Le plus strict de deux paliers : seuil le plus bas, chaque multiplicateur le plus haut.
fn stricter_tier(
    a: Option<LongContextTier>,
    b: Option<LongContextTier>,
) -> Option<LongContextTier> {
    match (a, b) {
        (Some(a), Some(b)) => {
            let (ai, ao, ar, aw) = a.multipliers();
            let (bi, bo, br, bw) = b.multipliers();
            Some(LongContextTier {
                threshold_tokens: a.threshold_tokens.min(b.threshold_tokens),
                input_multiplier: ai.max(bi),
                output_multiplier: ao.max(bo),
                cache_read_multiplier: Some(ar.max(br)),
                cache_write_multiplier: Some(aw.max(bw)),
            })
        }
        (a, b) => a.or(b),
    }
}

/// Palier long d'un identifiant exact du catalogue, `None` sinon. Sur un modèle renvoyé par une
/// surcharge, lire plutôt [`NativePrice::long_context`]. Le calcul du coût l'applique.
pub fn native_long_context(model: &str) -> Option<LongContextTier> {
    NATIVE_TIERS
        .iter()
        .find(|(id, _)| *id == model)
        .map(|(_, t)| *t)
}

/// Ligne de prix acceptable : identifiant non vide, chaque prix présent fini et positif ou nul.
pub fn model_price_is_valid(p: &ModelPrice) -> bool {
    !p.model_id.trim().is_empty()
        && [p.input, p.output, p.cache_read, p.cache_write]
            .into_iter()
            .flatten()
            .all(|v| v.is_finite() && v >= 0.0)
}

/// Clé kv des prix personnalisés de la page /usage ("Model prices").
pub const MODEL_PRICES_KEY: &str = "usage.model_prices";

/// Prix personnalisés enregistrés, validés ligne par ligne : une ligne illisible ou invalide
/// (voir [`model_price_is_valid`]) est écartée seule, avec un avertissement qui ne nomme que
/// l'identifiant du modèle. Liste vide si rien n'est enregistré.
pub fn load_model_prices(store: &FondationStore) -> Vec<ModelPrice> {
    let Some(value) = store.get_kv(MODEL_PRICES_KEY).ok().flatten() else {
        return Vec::new();
    };
    let Value::Array(rows) = value else {
        tracing::warn!("model_prices_not_a_list");
        return Vec::new();
    };
    rows.into_iter()
        .filter_map(|row| {
            let model_id = row
                .get("model_id")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string();
            match serde_json::from_value::<ModelPrice>(row) {
                Ok(p) if model_price_is_valid(&p) => Some(p),
                _ => {
                    tracing::warn!(model_id = %model_id, "model_price_row_skipped");
                    None
                }
            }
        })
        .collect()
}

/// Prix effectifs d'un modèle avec les prix personnalisés : (taux, source).
/// Un renvoi (`map_to`) prend les prix du modèle cible (sans boucle, 8 sauts au plus).
pub fn effective_rates(model: &str, prices: &[ModelPrice]) -> ((f64, f64, f64, f64), &'static str) {
    let mut target = model.to_string();
    let mut custom = false;
    for _ in 0..8 {
        match prices.iter().find(|p| p.model_id == target) {
            Some(p) => {
                custom = true;
                if let Some(m) = p.map_to.as_ref().filter(|m| !m.is_empty() && **m != target) {
                    target = m.clone();
                    continue;
                }
                let (i, o, cr, cw) = price_per_mtok(&target);
                let r = (
                    p.input.unwrap_or(i),
                    p.output.unwrap_or(o),
                    p.cache_read.unwrap_or(cr),
                    p.cache_write.unwrap_or(cw),
                );
                return (r, "custom");
            }
            None => break,
        }
    }
    let r = price_per_mtok(&target);
    let src = if custom {
        "custom"
    } else if r == (0.0, 0.0, 0.0, 0.0) {
        "unpriced"
    } else {
        "automatic"
    };
    (r, src)
}

fn cost_with(r: (f64, f64, f64, f64), t: &TokenCounts) -> f64 {
    let (i, o, cr, cw) = r;
    (t.input_tokens as f64 * i
        + t.output_tokens as f64 * o
        + t.cache_read_tokens as f64 * cr
        + t.cache_write_tokens as f64 * cw)
        / 1_000_000.0
}

#[allow(dead_code)]
fn cost_of(model: &str, t: &TokenCounts) -> f64 {
    let (i, o, cr, cw) = price_per_mtok(model);
    (t.input_tokens as f64 * i
        + t.output_tokens as f64 * o
        + t.cache_read_tokens as f64 * cr
        + t.cache_write_tokens as f64 * cw)
        / 1_000_000.0
}

/// Tokens of one Fondation turn from the usage ledger, kept on the report (not serialized) so
/// the agent-log merge can drop the turns its logs already count (same provider session).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct LedgerTokens {
    pub thread_id: String,
    pub session_id: Option<String>,
    /// Driver kind ("claude", "codex"...): key of the per-agent split of days and hours.
    pub provider_kind: String,
    pub provider: String,
    pub model: String,
    pub hour: String,
    pub day: String,
    pub tokens: TokenCounts,
    /// Cost the provider reported, used when the model has no price.
    pub reported_cost_usd: f64,
}

/// Usage of one conversation (Fondation thread), from the ledger. A deleted thread keeps its
/// numbers and shows as "Deleted conversation".
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ThreadUsage {
    pub thread_id: String,
    pub title: String,
    #[serde(default)]
    pub deleted: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    pub runs: u64,
    pub messages: u64,
    pub last_active_ms: i64,
    #[serde(flatten)]
    pub tokens: TokenCounts,
}

/// Title shown for a thread that no longer exists.
pub const DELETED_THREAD_TITLE: &str = "Deleted conversation";
/// Name shown for a project that no longer exists.
pub const DELETED_PROJECT_NAME: &str = "Deleted project";
/// Conversations listed in `by_thread`, most expensive first.
const MAX_THREADS: usize = 100;

/// Fondation usage reports from the ledger.
pub trait UsageReports {
    /// Statistiques Fondation depuis `since_ms` (threads, messages utilisateur, runs, lignes).
    fn usage_report(&self, since_ms: i64) -> Result<UsageReport, StoreError> {
        self.usage_report_tz(since_ms, 0)
    }

    /// Comme `usage_report`, avec des jours locaux pour un fuseau à `offset_min` minutes d'UTC.
    /// Les chiffres viennent du registre d'usage (`usage_ledger`) : un thread supprimé, archivé
    /// puis purgé, ou un projet supprimé garde ses tours, messages, lignes et tokens.
    fn usage_report_tz(&self, since_ms: i64, offset_min: i32) -> Result<UsageReport, StoreError>;
}
impl UsageReports for FondationStore {
    fn usage_report_tz(&self, since_ms: i64, offset_min: i32) -> Result<UsageReport, StoreError> {
        let (projects, titles, rows) = self.with_ext_reader(crate::ledger::EXT_ID, |conn| {
            let mut projects: HashMap<String, String> = HashMap::new();
            {
                let mut stmt = conn.prepare("SELECT payload FROM proj_projects")?;
                for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                    if let Some(p) = fondation_store::decode_row::<Project>("proj_projects", &r?) {
                        projects.insert(p.id, p.name);
                    }
                }
            }
            let mut titles: HashMap<String, String> = HashMap::new();
            {
                let mut stmt = conn.prepare("SELECT payload FROM proj_threads")?;
                for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                    if let Ok(t) = rmp_serde::from_slice::<ThreadSummary>(&r?) {
                        titles.insert(t.id, t.title);
                    }
                }
            }
            let rows = crate::ledger::ledger_rows_since(conn, since_ms)?;
            Ok((projects, titles, rows))
        })?;

        let mut by_day: BTreeMap<String, DayUsage> = BTreeMap::new();
        let mut by_hour: BTreeMap<String, HourUsage> = BTreeMap::new();
        let mut by_model: HashMap<(String, String), (HashSet<String>, u64)> = HashMap::new();
        let mut by_project: HashMap<String, (HashSet<String>, u64)> = HashMap::new();
        let mut by_thread: HashMap<String, ThreadUsage> = HashMap::new();
        let mut active_threads: HashSet<String> = HashSet::new();
        let mut ledger_tokens: Vec<LedgerTokens> = Vec::new();
        let mut totals = UsageTotals::default();
        for row in &rows {
            let day = local_day_from_ms(row.started_at_ms, offset_min);
            let hour = hour_from_ms(row.started_at_ms);
            let msgs = row.user_messages;
            let du = by_day.entry(day.clone()).or_insert_with(|| DayUsage {
                day: day.clone(),
                ..Default::default()
            });
            du.runs += 1;
            du.messages += msgs;
            by_hour
                .entry(hour.clone())
                .or_insert_with(|| HourUsage {
                    hour: hour.clone(),
                    ..Default::default()
                })
                .messages += msgs;
            totals.runs += 1;
            totals.messages += msgs;
            totals.lines_added += row.lines_added;
            totals.lines_removed += row.lines_removed;
            active_threads.insert(row.thread_id.clone());
            let provider = if row.provider_instance_id.is_empty() {
                row.provider_kind.clone()
            } else {
                row.provider_instance_id.clone()
            };
            let model = row
                .model
                .clone()
                .filter(|m| !m.is_empty())
                .unwrap_or_else(|| "default".into());
            let e = by_model
                .entry((provider.clone(), model.clone()))
                .or_default();
            e.0.insert(row.thread_id.clone());
            e.1 += msgs;
            if let Some(pid) = row.project_id.as_ref().filter(|p| !p.is_empty()) {
                let p = by_project.entry(pid.clone()).or_default();
                p.0.insert(row.thread_id.clone());
                p.1 += msgs;
            }
            let tu = by_thread.entry(row.thread_id.clone()).or_insert_with(|| {
                match titles.get(&row.thread_id) {
                    Some(t) => ThreadUsage {
                        thread_id: row.thread_id.clone(),
                        title: t.clone(),
                        ..Default::default()
                    },
                    None => ThreadUsage {
                        thread_id: row.thread_id.clone(),
                        title: DELETED_THREAD_TITLE.into(),
                        deleted: true,
                        ..Default::default()
                    },
                }
            });
            tu.runs += 1;
            tu.messages += msgs;
            tu.last_active_ms = tu
                .last_active_ms
                .max(row.finished_at_ms.unwrap_or(row.started_at_ms));
            if tu.project_id.is_none() {
                tu.project_id = row.project_id.clone();
            }
            if row.has_tokens() {
                ledger_tokens.push(LedgerTokens {
                    thread_id: row.thread_id.clone(),
                    session_id: row.session_id.clone().filter(|s| !s.is_empty()),
                    provider_kind: row.provider_kind.clone(),
                    provider,
                    model,
                    hour,
                    day,
                    tokens: TokenCounts {
                        input_tokens: row.input_tokens,
                        output_tokens: row.output_tokens,
                        cache_read_tokens: row.cache_read_tokens,
                        cache_write_tokens: row.cache_write_tokens,
                        reasoning_tokens: row.reasoning_tokens,
                        ..Default::default()
                    },
                    reported_cost_usd: row.cost_usd,
                });
            }
        }
        totals.threads = active_threads.len() as u64;

        let mut models: Vec<ModelUsage> = by_model
            .into_iter()
            .map(|((provider, model), (ts, msgs))| ModelUsage {
                source: "fondation".into(),
                provider,
                model,
                threads: ts.len() as u64,
                messages: msgs,
                tokens: TokenCounts::default(),
                rates: None,
                price_source: String::new(),
            })
            .collect();
        models.sort_by_key(|m| std::cmp::Reverse(m.messages));
        let mut projs: Vec<ProjectUsage> = by_project
            .into_iter()
            .map(|(pid, (ts, msgs))| ProjectUsage {
                name: projects
                    .get(&pid)
                    .cloned()
                    .unwrap_or_else(|| DELETED_PROJECT_NAME.into()),
                project_id: pid,
                threads: ts.len() as u64,
                messages: msgs,
            })
            .collect();
        projs.sort_by_key(|p| std::cmp::Reverse(p.messages));

        let mut report = UsageReport {
            since_ms,
            since_day: local_day_from_ms(since_ms, offset_min),
            tz_offset_min: offset_min,
            totals,
            by_day: by_day.into_values().collect(),
            by_hour: by_hour.into_values().collect(),
            by_model: models,
            by_project: projs,
            by_thread: by_thread.into_values().collect(),
            ledger_tokens,
            ..Default::default()
        };
        apply_ledger_tokens(&mut report, &HashSet::new(), &[]);
        Ok(report)
    }
}

/// (Re)prices the ledger tokens of the report with `prices` and adds them to the totals, days,
/// hours and Fondation models, leaving out the turns whose provider session is in `covered`
/// (their agent log is merged separately, so they would count twice). Per-conversation
/// numbers (`by_thread`) always keep every turn. Safe to call again: token fields that come
/// from the ledger are reset first.
pub fn apply_ledger_tokens(
    report: &mut UsageReport,
    covered: &HashSet<String>,
    prices: &[ModelPrice],
) {
    report.totals.tokens = TokenCounts::default();
    for d in &mut report.by_day {
        d.tokens = TokenCounts::default();
        d.sources.clear();
    }
    for h in &mut report.by_hour {
        h.tokens = TokenCounts::default();
        h.sources.clear();
    }
    for m in report
        .by_model
        .iter_mut()
        .filter(|m| m.source == "fondation")
    {
        m.tokens = TokenCounts::default();
    }
    for t in &mut report.by_thread {
        t.tokens = TokenCounts::default();
    }
    let mut rates_of: HashMap<String, ModelRates> = HashMap::new();
    let ledger = std::mem::take(&mut report.ledger_tokens);
    for lt in &ledger {
        let rates = *rates_of
            .entry(lt.model.clone())
            .or_insert_with(|| effective_rates(&lt.model, prices));
        let mut t = lt.tokens.clone();
        t.price(rates.0);
        if rates.1 == "unpriced" && lt.reported_cost_usd > 0.0 {
            t.cost_usd = lt.reported_cost_usd;
        }
        if let Some(tu) = report
            .by_thread
            .iter_mut()
            .find(|x| x.thread_id == lt.thread_id)
        {
            tu.tokens.add(&t);
        }
        if lt.session_id.as_ref().is_some_and(|s| covered.contains(s)) {
            continue;
        }
        report.totals.tokens.add(&t);
        let src = if lt.provider_kind.is_empty() {
            "fondation".to_string()
        } else {
            lt.provider_kind.clone()
        };
        if let Some(d) = report.by_day.iter_mut().find(|d| d.day == lt.day) {
            d.tokens.add(&t);
            d.sources.entry(src.clone()).or_default().add(&t);
        }
        if let Some(h) = report.by_hour.iter_mut().find(|h| h.hour == lt.hour) {
            h.tokens.add(&t);
            h.sources.entry(src).or_default().add(&t);
        }
        if let Some(m) = report
            .by_model
            .iter_mut()
            .find(|m| m.source == "fondation" && m.provider == lt.provider && m.model == lt.model)
        {
            m.tokens.add(&t);
            m.rates = Some([rates.0.0, rates.0.1, rates.0.2, rates.0.3]);
            m.price_source = rates.1.to_string();
        }
    }
    report.ledger_tokens = ledger;
    report.by_thread.sort_by(|a, b| {
        b.tokens
            .cost_usd
            .total_cmp(&a.tokens.cost_usd)
            .then(b.runs.cmp(&a.runs))
            .then(b.last_active_ms.cmp(&a.last_active_ms))
    });
    report.by_thread.truncate(MAX_THREADS);
}

/// Provider session of an agent log file: a Claude Code transcript is `<session>.jsonl`, a
/// Codex session is `rollout-<time>-<thread uuid>.jsonl(.zst)`.
fn log_session_id(path: &Path) -> Option<String> {
    let name = path.file_name()?.to_str()?;
    let stem = name
        .strip_suffix(".jsonl.zst")
        .or_else(|| name.strip_suffix(".jsonl"))?;
    if stem.starts_with("rollout-") {
        let n = stem.len();
        (n > 36).then(|| stem[n - 36..].to_string())
    } else {
        Some(stem.to_string())
    }
}

// ── Journaux Claude Code ──

/// Agrégat d'un fichier : (heure "AAAA-MM-JJTHH", modèle) vers tokens.
type FileBuckets = HashMap<(String, String), (TokenCounts, u64)>;

/// Nombre de `message.id` gardés en fin de fichier pour dédoublonner les lignes ajoutées ensuite
/// (les blocs d'un même message arrivent sur des lignes voisines).
const TAIL_IDS: usize = 16;

/// Un journal indexé : taille et mtime vus, octets déjà lus, empreinte du début du fichier.
#[derive(Debug, Clone, Default)]
struct CachedFile {
    size: u64,
    mtime: i64,
    /// Fin de la dernière ligne complète lue : la lecture suivante reprend ici.
    offset: u64,
    /// Empreinte des premiers octets : un fichier réécrit est relu en entier.
    head: u64,
    tail_ids: Vec<String>,
    buckets: FileBuckets,
}

/// Index des journaux d'agents, partagé par tout le daemon et gardé sur disque
/// (`usage-scan-cache-v1.json`, comme `usage-scan-cache-v18.json` de T3).
#[derive(Default)]
struct ScanIndex {
    files: HashMap<PathBuf, CachedFile>,
    loaded: bool,
}

fn index() -> &'static Mutex<ScanIndex> {
    static C: OnceLock<Mutex<ScanIndex>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(ScanIndex::default()))
}

/// Un seul balayage à la fois : un second appel attend puis trouve l'index à jour.
fn scan_lock() -> &'static Mutex<()> {
    static L: OnceLock<Mutex<()>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(()))
}

static SCAN_CACHE_PATH: OnceLock<PathBuf> = OnceLock::new();

/// Fichier de l'index persistant. Sans appel, l'index reste en mémoire (tests).
pub fn set_scan_cache_path(path: PathBuf) {
    let _ = SCAN_CACHE_PATH.set(path);
}

pub fn scan_cache_path() -> Option<&'static Path> {
    SCAN_CACHE_PATH.get().map(PathBuf::as_path)
}

const INDEX_VERSION: u32 = 1;

#[derive(Serialize, Deserialize)]
struct StoredBucket {
    h: String,
    m: String,
    n: u64,
    /// entrée, sortie, cache lu, cache écrit, raisonnement
    t: [u64; 5],
    #[serde(default, skip_serializing_if = "is_zero_speed")]
    s: [[u64; 4]; 2],
}

fn is_zero_speed(s: &[[u64; 4]; 2]) -> bool {
    s.iter().all(|r| r.iter().all(|v| *v == 0))
}

#[derive(Serialize, Deserialize)]
struct StoredFile {
    s: u64,
    m: i64,
    o: u64,
    hd: u64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    ids: Vec<String>,
    b: Vec<StoredBucket>,
}

#[derive(Serialize, Deserialize)]
struct StoredIndex {
    version: u32,
    files: HashMap<String, StoredFile>,
}

impl CachedFile {
    fn to_stored(&self, keep_ids: bool) -> StoredFile {
        StoredFile {
            s: self.size,
            m: self.mtime,
            o: self.offset,
            hd: self.head,
            ids: if keep_ids {
                self.tail_ids.clone()
            } else {
                Vec::new()
            },
            b: self
                .buckets
                .iter()
                .map(|((h, m), (t, n))| StoredBucket {
                    h: h.clone(),
                    m: m.clone(),
                    n: *n,
                    t: [
                        t.input_tokens,
                        t.output_tokens,
                        t.cache_read_tokens,
                        t.cache_write_tokens,
                        t.reasoning_tokens,
                    ],
                    s: t.speed_tokens,
                })
                .collect(),
        }
    }

    fn from_stored(f: StoredFile) -> Self {
        let buckets =
            f.b.into_iter()
                .map(|b| {
                    let t = TokenCounts {
                        input_tokens: b.t[0],
                        output_tokens: b.t[1],
                        cache_read_tokens: b.t[2],
                        cache_write_tokens: b.t[3],
                        reasoning_tokens: b.t[4],
                        speed_tokens: b.s,
                        ..Default::default()
                    };
                    ((b.h, b.m), (t, b.n))
                })
                .collect();
        Self {
            size: f.s,
            mtime: f.m,
            offset: f.o,
            head: f.hd,
            tail_ids: f.ids,
            buckets,
        }
    }
}

fn ensure_loaded(ix: &mut ScanIndex) {
    if ix.loaded {
        return;
    }
    ix.loaded = true;
    let Some(path) = scan_cache_path() else {
        return;
    };
    let Ok(bytes) = fs::read(path) else { return };
    let Ok(stored) = serde_json::from_slice::<StoredIndex>(&bytes) else {
        return;
    };
    if stored.version != INDEX_VERSION {
        return;
    }
    for (p, f) in stored.files {
        ix.files
            .entry(PathBuf::from(p))
            .or_insert_with(|| CachedFile::from_stored(f));
    }
}

/// Écrit l'index (fichier temporaire puis renommage). Les identifiants de fin de fichier
/// ne sont gardés que pour les journaux récents, encore susceptibles de grandir.
fn save_index(ix: &ScanIndex) {
    let Some(path) = scan_cache_path() else {
        return;
    };
    let recent = now_epoch_ms() - 3 * 86_400_000;
    let stored = StoredIndex {
        version: INDEX_VERSION,
        files: ix
            .files
            .iter()
            .map(|(p, f)| {
                (
                    p.to_string_lossy().into_owned(),
                    f.to_stored(f.mtime >= recent),
                )
            })
            .collect(),
    };
    let Ok(bytes) = serde_json::to_vec(&stored) else {
        return;
    };
    if let Some(dir) = path.parent() {
        let _ = fs::create_dir_all(dir);
    }
    let tmp = path.with_extension("json.tmp");
    if fs::write(&tmp, bytes).is_ok() {
        let _ = fs::rename(&tmp, path);
    }
}

/// Wall-clock time in milliseconds since the Unix epoch.
pub fn now_epoch_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Avancement du balayage en cours (fichiers et octets à lire), pour la page Usage.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ScanProgress {
    pub files_total: u64,
    pub files_done: u64,
    pub bytes_total: u64,
    pub bytes_done: u64,
}

struct ProgressCounters {
    active: AtomicBool,
    files_total: AtomicU64,
    files_done: AtomicU64,
    bytes_total: AtomicU64,
    bytes_done: AtomicU64,
}

static PROGRESS: ProgressCounters = ProgressCounters {
    active: AtomicBool::new(false),
    files_total: AtomicU64::new(0),
    files_done: AtomicU64::new(0),
    bytes_total: AtomicU64::new(0),
    bytes_done: AtomicU64::new(0),
};

/// `Some` pendant qu'un balayage lit des journaux, `None` sinon.
pub fn scan_progress() -> Option<ScanProgress> {
    if !PROGRESS.active.load(Ordering::Relaxed) {
        return None;
    }
    Some(ScanProgress {
        files_total: PROGRESS.files_total.load(Ordering::Relaxed),
        files_done: PROGRESS.files_done.load(Ordering::Relaxed),
        bytes_total: PROGRESS.bytes_total.load(Ordering::Relaxed),
        bytes_done: PROGRESS.bytes_done.load(Ordering::Relaxed),
    })
}

fn collect_jsonl(dir: &Path, depth: usize, since_ms: i64, out: &mut Vec<(PathBuf, u64, i64)>) {
    if depth == 0 {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let p = e.path();
        let Ok(md) = e.metadata() else { continue };
        if md.is_dir() {
            collect_jsonl(&p, depth - 1, since_ms, out);
        } else if p.extension().and_then(|x| x.to_str()) == Some("jsonl") || is_codex_zst(&p) {
            let mtime = md
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            if mtime >= since_ms {
                out.push((p, md.len(), mtime));
            }
        }
    }
}

/// Session Codex compressée (`rollout-*.jsonl.zst`) : Codex compresse ses anciennes sessions.
fn is_codex_zst(p: &Path) -> bool {
    p.file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| n.starts_with("rollout-") && n.ends_with(".jsonl.zst"))
}

/// Empreinte FNV-1a des 256 premiers octets (stable d'une version à l'autre).
fn head_hash(path: &Path) -> u64 {
    use std::io::Read;
    let mut buf = [0u8; 256];
    let n = fs::File::open(path)
        .and_then(|mut f| f.read(&mut buf))
        .unwrap_or(0);
    buf[..n].iter().fold(0xcbf2_9ce4_8422_2325u64, |h, b| {
        (h ^ u64::from(*b)).wrapping_mul(0x0100_0000_01b3)
    })
}

/// Lit un journal Claude Code à partir de `offset` (0 : en entier). Une ligne par bloc de contenu,
/// même `message.id` répété : on déduplique, `seed` donnant les derniers identifiants déjà comptés.
/// Renvoie les tokens lus, la fin de la dernière ligne complète et les derniers identifiants.
fn parse_claude_from(path: &Path, offset: u64, seed: &[String]) -> (FileBuckets, u64, Vec<String>) {
    use std::io::{Seek, SeekFrom};
    let mut buckets: FileBuckets = HashMap::new();
    let mut tail: std::collections::VecDeque<String> = seed.iter().cloned().collect();
    let Ok(mut f) = fs::File::open(path) else {
        return (buckets, offset, seed.to_vec());
    };
    if offset > 0 && f.seek(SeekFrom::Start(offset)).is_err() {
        return (buckets, offset, seed.to_vec());
    }
    let mut reader = BufReader::with_capacity(1 << 16, f);
    let mut seen: HashSet<String> = seed.iter().cloned().collect();
    let mut buf = Vec::new();
    let mut pos = offset;
    loop {
        buf.clear();
        let n = match reader.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        // Ligne en cours d'écriture : relue au prochain balayage.
        if buf.last() != Some(&b'\n') {
            break;
        }
        pos += n as u64;
        // Filtre rapide avant tout parse JSON.
        if !contains(&buf, b"\"usage\"") || !contains(&buf, b"\"assistant\"") {
            continue;
        }
        let Ok(v) = serde_json::from_slice::<Value>(&buf) else {
            continue;
        };
        let Some(msg) = v.get("message") else {
            continue;
        };
        let Some(usage) = msg.get("usage") else {
            continue;
        };
        let id = msg
            .get("id")
            .and_then(Value::as_str)
            .or_else(|| v.get("requestId").and_then(Value::as_str))
            .unwrap_or_default();
        if !id.is_empty() {
            if !seen.insert(id.to_string()) {
                continue;
            }
            tail.push_back(id.to_string());
            if tail.len() > TAIL_IDS {
                tail.pop_front();
            }
        }
        let model = msg
            .get("model")
            .and_then(Value::as_str)
            .unwrap_or("unknown")
            .to_string();
        if model == "<synthetic>" {
            continue;
        }
        let day = v
            .get("timestamp")
            .and_then(Value::as_str)
            .map(|t| t.chars().take(13).collect::<String>())
            .unwrap_or_default();
        if day.len() != 13 {
            continue;
        }
        let n = |k: &str| usage.get(k).and_then(Value::as_u64).unwrap_or(0);
        let mut t = TokenCounts {
            input_tokens: n("input_tokens"),
            output_tokens: n("output_tokens"),
            cache_read_tokens: n("cache_read_input_tokens"),
            cache_write_tokens: n("cache_creation_input_tokens"),
            reasoning_tokens: usage
                .get("reasoning_output_tokens")
                .or_else(|| usage.pointer("/output_tokens_details/reasoning_tokens"))
                .and_then(Value::as_u64)
                .unwrap_or(0),
            ..Default::default()
        };
        if let Some(k) = speed_index(&v) {
            t.speed_tokens[k] = [
                t.input_tokens,
                t.output_tokens,
                t.cache_read_tokens,
                t.cache_write_tokens,
            ];
        }
        let e = buckets.entry((day, model)).or_default();
        e.0.add(&t);
        e.1 += 1;
    }
    (buckets, pos, tail.into_iter().collect())
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

// ── Sessions Codex ──

/// Compteurs Codex (`input_tokens` inclut la part servie par le cache).
#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct CodexUsage {
    input: u64,
    cached: u64,
    cache_write: u64,
    output: u64,
    reasoning: u64,
}

impl CodexUsage {
    fn read(v: Option<&Value>) -> Option<Self> {
        let v = v?.as_object()?;
        let n = |k: &str| v.get(k).and_then(Value::as_u64).unwrap_or(0);
        // Comme `readCodexTokenUsage` de T3 : entrée et sortie obligatoires.
        v.get("input_tokens")?.as_u64()?;
        v.get("output_tokens")?.as_u64()?;
        Some(Self {
            input: n("input_tokens"),
            cached: n("cached_input_tokens"),
            cache_write: n("cache_write_input_tokens"),
            output: n("output_tokens"),
            reasoning: n("reasoning_output_tokens"),
        })
    }

    fn plus(self, o: Self) -> Self {
        Self {
            input: self.input + o.input,
            cached: self.cached + o.cached,
            cache_write: self.cache_write + o.cache_write,
            output: self.output + o.output,
            reasoning: self.reasoning + o.reasoning,
        }
    }

    /// `self - prev`, ou `None` si un compteur recule (session repartie de zéro).
    fn minus(self, prev: Self) -> Option<Self> {
        Some(Self {
            input: self.input.checked_sub(prev.input)?,
            cached: self.cached.checked_sub(prev.cached)?,
            cache_write: self.cache_write.checked_sub(prev.cache_write)?,
            output: self.output.checked_sub(prev.output)?,
            reasoning: self.reasoning.checked_sub(prev.reasoning)?,
        })
    }

    fn is_zero(&self) -> bool {
        self.input == 0 && self.output == 0 && self.cache_write == 0
    }

    fn tokens(&self) -> TokenCounts {
        let cached = self.cached.min(self.input);
        TokenCounts {
            input_tokens: self.input - cached,
            output_tokens: self.output,
            cache_read_tokens: cached,
            cache_write_tokens: self.cache_write,
            reasoning_tokens: self.reasoning,
            ..Default::default()
        }
    }
}

/// Parse une session Codex (`rollout-*.jsonl`), comme `parseCodexRecord` de T3 :
/// - `turn_context` donne le modèle ;
/// - `event_msg/token_count` porte le cumul de la session (`total_token_usage`) : on compte
///   l'écart avec le cumul précédent, ou `last_token_usage` quand le cumul manque ;
/// - `token_usage_record` (versions récentes) donne l'usage d'une requête, dédupliqué par
///   `response_id` ; le cumul suivant sert alors seulement de nouvelle base ;
/// - une session dupliquée (`forked_from_id`) recopie l'historique du parent : les
///   événements antérieurs à son `session_meta` ne sont pas recomptés.
fn parse_codex_file(path: &Path) -> FileBuckets {
    let mut buckets: FileBuckets = HashMap::new();
    let Ok(f) = fs::File::open(path) else {
        return buckets;
    };
    let mut reader: Box<dyn BufRead> = if is_codex_zst(path) {
        match zstd::stream::read::Decoder::new(f) {
            Ok(d) => Box::new(BufReader::with_capacity(1 << 16, d)),
            Err(_) => return buckets,
        }
    } else {
        Box::new(BufReader::with_capacity(1 << 16, f))
    };
    let mut buf = Vec::new();
    let mut model = String::new();
    let mut cumulative: Option<CodexUsage> = None;
    let mut last_sig: Option<CodexUsage> = None;
    let mut ledger = false;
    let mut fork_anchor: Option<String> = None;
    let mut seen_responses: HashSet<String> = HashSet::new();
    let add = |buckets: &mut FileBuckets, hour: &str, model: &str, u: CodexUsage| {
        if u.is_zero() {
            return;
        }
        let e = buckets
            .entry((hour.to_string(), model.to_string()))
            .or_default();
        e.0.add(&u.tokens());
        e.1 += 1;
    };
    loop {
        buf.clear();
        match reader.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        if !contains(&buf, b"\"token_count\"")
            && !contains(&buf, b"\"turn_context\"")
            && !contains(&buf, b"\"token_usage_record\"")
            && !contains(&buf, b"\"session_meta\"")
        {
            continue;
        }
        let Ok(v) = serde_json::from_slice::<Value>(&buf) else {
            continue;
        };
        let Some(payload) = v.get("payload").filter(|p| p.is_object()) else {
            continue;
        };
        let ts = v
            .get("timestamp")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let kind = v.get("type").and_then(Value::as_str).unwrap_or_default();
        match kind {
            "session_meta" => {
                let forked = payload
                    .get("forked_from_id")
                    .and_then(Value::as_str)
                    .is_some_and(|s| !s.is_empty());
                if forked && fork_anchor.is_none() && !ts.is_empty() {
                    fork_anchor = Some(ts.to_string());
                }
                continue;
            }
            "turn_context" => {
                ledger = false;
                if let Some(m) = payload.get("model").and_then(Value::as_str) {
                    model = m.to_string();
                }
                continue;
            }
            _ => {}
        }
        let hour: String = ts.chars().take(13).collect();
        let is_fork_copy = fork_anchor.as_deref().is_some_and(|a| ts < a);
        if kind == "token_usage_record" {
            let Some(u) = CodexUsage::read(payload.get("usage")) else {
                continue;
            };
            if model.is_empty() || hour.len() != 13 {
                continue;
            }
            let rid = payload
                .get("response_id")
                .and_then(Value::as_str)
                .unwrap_or_default();
            if !rid.is_empty() {
                ledger = true;
                cumulative = Some(cumulative.unwrap_or_default().plus(u));
                if is_fork_copy || !seen_responses.insert(rid.to_string()) {
                    continue;
                }
                add(&mut buckets, &hour, &model, u);
            }
            continue;
        }
        if payload.get("type").and_then(Value::as_str) != Some("token_count") {
            continue;
        }
        let Some(info) = payload.get("info").filter(|i| i.is_object()) else {
            continue;
        };
        let last = CodexUsage::read(info.get("last_token_usage"));
        let total = CodexUsage::read(info.get("total_token_usage"));
        if is_fork_copy || ledger || model.is_empty() || hour.len() != 13 {
            // Sert seulement de base pour les cumuls suivants.
            if let Some(t) = total {
                cumulative = Some(t);
            } else if let Some(l) = last.filter(|l| Some(*l) != last_sig) {
                cumulative = Some(cumulative.unwrap_or_default().plus(l));
            }
            last_sig = last;
            continue;
        }
        let delta = match total {
            Some(t) => {
                let d = match cumulative {
                    Some(prev) => t.minus(prev).or(last).unwrap_or(t),
                    None => t,
                };
                cumulative = Some(t);
                d
            }
            None => match last {
                // Même `last_token_usage` répété : un seul événement.
                Some(l) if Some(l) != last_sig => {
                    cumulative = Some(cumulative.unwrap_or_default().plus(l));
                    l
                }
                _ => {
                    last_sig = last;
                    continue;
                }
            },
        };
        last_sig = last;
        add(&mut buckets, &hour, &model, delta);
    }
    buckets
}

/// Dossier de Codex : `$CODEX_HOME` quand `home` est le vrai dossier personnel, sinon
/// `home/.codex` (un dossier personnel de test ne lit jamais la vraie installation).
fn codex_home(home: &Path) -> PathBuf {
    let real_home = std::env::var_os("HOME").map(PathBuf::from);
    match std::env::var_os("CODEX_HOME") {
        Some(p) if !p.is_empty() && real_home.as_deref() == Some(home) => PathBuf::from(p),
        _ => home.join(".codex"),
    }
}

/// Ajoute au rapport les tokens Claude Code depuis `since_ms`, lus sous `home/.claude/projects`.
/// Les fichiers inchangés (taille + mtime) sortent du cache mémoire.
pub fn merge_claude_usage(report: &mut UsageReport, home: &Path) {
    merge_claude_usage_with_prices(report, home, &[]);
}

/// Comme `merge_claude_usage`, avec les prix personnalisés de la page Usage ("Model prices").
/// Lit aussi les sessions Codex (voir `merge_agent_usage`).
pub fn merge_claude_usage_with_prices(
    report: &mut UsageReport,
    home: &Path,
    prices: &[ModelPrice],
) {
    let codex = codex_home(home);
    merge_agent_usage(report, home, &codex, prices);
}

/// Tarifs appliqués à un modèle et leur origine ("automatic", "custom"...).
type ModelRates = ((f64, f64, f64, f64), &'static str);

fn extra_claude_dirs() -> &'static Mutex<Vec<PathBuf>> {
    static D: OnceLock<Mutex<Vec<PathBuf>>> = OnceLock::new();
    D.get_or_init(|| Mutex::new(Vec::new()))
}

/// Autres dossiers de configuration Claude (un `CLAUDE_CONFIG_DIR` par compte, réglé sur une
/// instance de provider) : leurs journaux `projects/` comptent aussi, comme `~/.claude`.
/// Lus seulement quand `home` est le vrai dossier personnel (un dossier de test les ignore).
pub fn set_extra_claude_dirs(dirs: Vec<PathBuf>) {
    *extra_claude_dirs().lock() = dirs;
}

/// Journaux d'agents à lire : Claude Code (`home/.claude/projects` et les autres comptes) et Codex.
fn agent_roots(home: &Path, codex: &Path) -> Vec<(PathBuf, usize, &'static str)> {
    let main = home.join(".claude");
    let mut roots = vec![
        (main.join("projects"), 4, "claude"),
        // sessions/AAAA/MM/JJ/rollout-*.jsonl(.zst)
        (codex.join("sessions"), 5, "codex"),
        (codex.join("archived_sessions"), 2, "codex"),
    ];
    let real_home = std::env::var_os("HOME").map(PathBuf::from);
    if real_home.as_deref() == Some(home) {
        for d in extra_claude_dirs().lock().iter() {
            let projects = d.join("projects");
            if *d != main && !roots.iter().any(|(r, _, _)| *r == projects) {
                roots.push((projects, 4, "claude"));
            }
        }
    }
    roots
}

/// Met l'index à jour pour les journaux modifiés depuis `since_ms` : un fichier inchangé
/// (taille + mtime) n'est pas relu, un journal Claude qui a grandi n'est lu qu'à partir
/// des octets nouveaux, un fichier réécrit est relu en entier. L'appelant tient `scan_lock`.
fn refresh_index(
    home: &Path,
    codex: &Path,
    since_ms: i64,
) -> (Vec<(PathBuf, &'static str)>, AgentScanInfo) {
    let roots = agent_roots(home, codex);
    let mut files: Vec<(PathBuf, u64, i64, &'static str)> = Vec::new();
    for (dir, depth, source) in &roots {
        let mut v = Vec::new();
        collect_jsonl(dir, *depth, since_ms, &mut v);
        files.extend(v.into_iter().map(|(p, s, m)| (p, s, m, *source)));
    }

    let mut info = AgentScanInfo::default();
    // (chemin, taille, mtime, source, état connu)
    let mut todo: Vec<(PathBuf, u64, i64, &'static str, Option<CachedFile>)> = Vec::new();
    let removed;
    {
        let mut ix = index().lock();
        ensure_loaded(&mut ix);
        for (p, size, mtime, src) in &files {
            match ix.files.get(p) {
                Some(cf) if cf.size == *size && cf.mtime == *mtime => info.files_cached += 1,
                prior => todo.push((p.clone(), *size, *mtime, *src, prior.cloned())),
            }
        }
        // Journaux supprimés : sortis de l'index.
        let present: HashSet<&PathBuf> = files.iter().map(|f| &f.0).collect();
        let before = ix.files.len();
        // Au-delà de la fenêtre maximale de la page (365 jours) : oubliés.
        let oldest = now_epoch_ms() - 400 * 86_400_000;
        ix.files.retain(|p, cf| {
            let outside = !roots.iter().any(|(r, _, _)| p.starts_with(r));
            outside || (cf.mtime >= oldest && (cf.mtime < since_ms || present.contains(p)))
        });
        removed = ix.files.len() != before;
    }
    info.files_scanned = todo.len() as u64;
    let to_read = |t: &(PathBuf, u64, i64, &'static str, Option<CachedFile>)| match &t.4 {
        Some(cf) if t.3 == "claude" && cf.offset <= t.1 => t.1 - cf.offset,
        _ => t.1,
    };
    info.bytes_scanned = todo.iter().map(to_read).sum();

    if !todo.is_empty() {
        PROGRESS
            .files_total
            .store(todo.len() as u64, Ordering::Relaxed);
        PROGRESS.files_done.store(0, Ordering::Relaxed);
        PROGRESS
            .bytes_total
            .store(info.bytes_scanned, Ordering::Relaxed);
        PROGRESS.bytes_done.store(0, Ordering::Relaxed);
        PROGRESS.active.store(true, Ordering::Relaxed);
        // Gros fichiers d'abord : les workers finissent ensemble.
        todo.sort_by_key(|t| std::cmp::Reverse(t.1));
        let workers = std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(8)
            .clamp(2, 8)
            .min(todo.len());
        let chunks: Vec<Vec<_>> = (0..workers)
            .map(|w| todo.iter().skip(w).step_by(workers).cloned().collect())
            .collect();
        let parsed: Vec<(PathBuf, CachedFile)> = std::thread::scope(|s| {
            let handles: Vec<_> = chunks
                .into_iter()
                .map(|chunk| {
                    s.spawn(move || {
                        chunk
                            .into_iter()
                            .map(|(p, size, mtime, src, prior)| {
                                let cf = index_file(&p, size, mtime, src, prior);
                                PROGRESS.files_done.fetch_add(1, Ordering::Relaxed);
                                (p, cf)
                            })
                            .collect::<Vec<_>>()
                    })
                })
                .collect();
            handles
                .into_iter()
                .flat_map(|h| h.join().unwrap_or_default())
                .collect()
        });
        PROGRESS.active.store(false, Ordering::Relaxed);
        let mut ix = index().lock();
        for (p, cf) in parsed {
            ix.files.insert(p, cf);
        }
        save_index(&ix);
    } else if removed {
        save_index(&index().lock());
    }
    (
        files.into_iter().map(|(p, _, _, src)| (p, src)).collect(),
        info,
    )
}

/// Lit un journal, en reprenant après `prior.offset` quand le fichier a seulement grandi.
fn index_file(
    path: &Path,
    size: u64,
    mtime: i64,
    src: &str,
    prior: Option<CachedFile>,
) -> CachedFile {
    let head = head_hash(path);
    if src == "codex" {
        let buckets = parse_codex_file(path);
        PROGRESS.bytes_done.fetch_add(size, Ordering::Relaxed);
        return CachedFile {
            size,
            mtime,
            offset: size,
            head,
            tail_ids: Vec::new(),
            buckets,
        };
    }
    match prior.filter(|p| p.head == head && p.offset <= size && p.offset > 0) {
        Some(mut cf) => {
            let (delta, offset, tail) = parse_claude_from(path, cf.offset, &cf.tail_ids);
            PROGRESS
                .bytes_done
                .fetch_add(size - cf.offset, Ordering::Relaxed);
            for (k, (t, n)) in delta {
                let e = cf.buckets.entry(k).or_default();
                e.0.add(&t);
                e.1 += n;
            }
            cf.size = size;
            cf.mtime = mtime;
            cf.offset = offset;
            cf.tail_ids = tail;
            cf
        }
        None => {
            let (buckets, offset, tail_ids) = parse_claude_from(path, 0, &[]);
            PROGRESS.bytes_done.fetch_add(size, Ordering::Relaxed);
            CachedFile {
                size,
                mtime,
                offset,
                head,
                tail_ids,
                buckets,
            }
        }
    }
}

/// Préchauffe l'index au démarrage du daemon (journaux des `days` derniers jours), sans rapport.
pub fn prewarm_agent_index(home: &Path, days: i64) {
    let codex = codex_home(home);
    let since = now_epoch_ms() - days * 86_400_000;
    let _scan = scan_lock().lock();
    let _ = refresh_index(home, &codex, since);
}

/// Journaux d'agents lus : Claude Code (`home/.claude/projects`) et Codex (`codex/sessions`,
/// `codex/archived_sessions`). Chaque modèle garde sa source ("claude" ou "codex").
pub fn merge_agent_usage(
    report: &mut UsageReport,
    home: &Path,
    codex: &Path,
    prices: &[ModelPrice],
) {
    let since_ms = report.since_ms;
    // Filtre à l'heure : "Past 24h" est une fenêtre glissante de 24 heures, comme T3.
    let since_hour = hour_from_ms(since_ms);
    let _scan = scan_lock().lock();
    let (files, info) = refresh_index(home, codex, since_ms);
    // Fondation turns whose provider session has a log here are counted from that log only.
    let covered: HashSet<String> = files
        .iter()
        .filter_map(|(p, _)| log_session_id(p))
        .collect();
    apply_ledger_tokens(report, &covered, prices);

    let ix = index().lock();
    let mut day_tokens: BTreeMap<String, (TokenCounts, BTreeMap<String, SourceAmount>)> =
        BTreeMap::new();
    let mut hour_tokens: BTreeMap<String, (TokenCounts, u64, BTreeMap<String, SourceAmount>)> =
        BTreeMap::new();
    let mut model_tokens: HashMap<(&'static str, String), (TokenCounts, u64)> = HashMap::new();
    let mut rates_of: HashMap<String, ModelRates> = HashMap::new();
    for (p, src) in &files {
        let Some(cf) = ix.files.get(p) else { continue };
        for ((hour, model), (t, msgs)) in &cf.buckets {
            // Jour local du client : l'heure UTC décalée de son fuseau.
            let day = match (report.tz_offset_min, hour_key_ms(hour)) {
                (0, _) | (_, None) => hour[..10].to_string(),
                (off, Some(ms)) => local_day_from_ms(ms, off),
            };
            let day = day.as_str();
            if hour.as_str() < since_hour.as_str() {
                continue;
            }
            let rates = *rates_of
                .entry(model.clone())
                .or_insert_with(|| effective_rates(model, prices));
            let mut t = t.clone();
            t.price(rates.0);
            let d = day_tokens.entry(day.to_string()).or_default();
            d.0.add(&t);
            d.1.entry(src.to_string()).or_default().add(&t);
            let h = hour_tokens.entry(hour.clone()).or_default();
            h.0.add(&t);
            h.1 += msgs;
            h.2.entry(src.to_string()).or_default().add(&t);
            let e = model_tokens.entry((src, model.clone())).or_default();
            e.0.add(&t);
            e.1 += msgs;
        }
    }
    drop(ix);

    for (day, (t, sources)) in day_tokens {
        report.totals.tokens.add(&t);
        match report.by_day.iter_mut().find(|d| d.day == day) {
            Some(d) => {
                d.tokens.add(&t);
                merge_sources(&mut d.sources, sources);
            }
            None => report.by_day.push(DayUsage {
                day,
                tokens: t,
                sources,
                ..Default::default()
            }),
        }
    }
    report.by_day.sort_by(|a, b| a.day.cmp(&b.day));
    for (hour, (t, msgs, sources)) in hour_tokens {
        match report.by_hour.iter_mut().find(|h| h.hour == hour) {
            Some(h) => {
                h.tokens.add(&t);
                merge_sources(&mut h.sources, sources);
            }
            None => report.by_hour.push(HourUsage {
                hour,
                messages: msgs,
                tokens: t,
                sources,
            }),
        }
    }
    report.by_hour.sort_by(|a, b| a.hour.cmp(&b.hour));
    let mut extra: Vec<ModelUsage> = model_tokens
        .into_iter()
        .map(|((src, model), (tokens, msgs))| ModelUsage {
            source: src.into(),
            provider: src.into(),
            rates: rates_of.get(&model).map(|r| [r.0.0, r.0.1, r.0.2, r.0.3]),
            price_source: rates_of
                .get(&model)
                .map(|r| r.1.to_string())
                .unwrap_or_default(),
            model,
            threads: 0,
            messages: msgs,
            tokens,
        })
        .collect();
    extra.sort_by(|a, b| b.tokens.cost_usd.total_cmp(&a.tokens.cost_usd));
    report.by_model.extend(extra);
    report.agent_scan = Some(info);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_bot_model_prices() {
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
        let p =
            native_model_price_with("gpt-6.2-sol", &[row("gpt-6.2-sol", None, Some(0.0))]).unwrap();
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
        // No tier on the pages for Opus 5.5 and Sonnet 5.5 (1M context at standard price).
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

    /// Un renvoi garde le palier le plus strict des identifiants traversés : Haiku renvoyé vers
    /// Sonnet garde son x5 au-delà de 100 000 tokens.
    #[test]
    fn mapped_model_keeps_the_stricter_tier() {
        let rows = [ModelPrice {
            model_id: "claude-haiku-5-5".into(),
            map_to: Some("claude-sonnet-5-5".into()),
            ..Default::default()
        }];
        let p = native_model_price_with("claude-haiku-5-5", &rows).unwrap();
        assert_eq!(p.resolved_model, "claude-sonnet-5-5");
        assert_eq!(p.long_context, Some(HAIKU_5_5_TIER));
        // Dans l'autre sens aussi.
        let rows = [ModelPrice {
            model_id: "claude-sonnet-5-5".into(),
            map_to: Some("claude-haiku-5-5".into()),
            ..Default::default()
        }];
        let p = native_model_price_with("claude-sonnet-5-5", &rows).unwrap();
        assert_eq!(p.long_context, Some(HAIKU_5_5_TIER));
        // Deux paliers différents : seuil le plus bas, multiplicateurs les plus hauts.
        let s = stricter_tier(Some(XAI_TIER), Some(GPT_6_TIER)).unwrap();
        assert_eq!(s.threshold_tokens, 199_999);
        assert_eq!(s.multipliers(), (2.0, 2.0, 2.0, 2.0));
        assert_eq!(stricter_tier(None, None), None);
    }

    #[test]
    fn mapped_grok_keeps_the_long_context_threshold() {
        let rows = [ModelPrice {
            model_id: "grok-9".into(),
            map_to: Some("grok-4.7".into()),
            ..Default::default()
        }];
        let p = native_model_price_with("grok-9", &rows).unwrap();
        assert_eq!(p.price.model_id, "grok-9");
        assert_eq!(p.resolved_model, "grok-4.7");
        assert_eq!(p.long_context, Some(XAI_TIER));
        assert_eq!(
            (
                p.price.input,
                p.price.output,
                p.price.cache_read,
                p.price.cache_write
            ),
            (Some(2.0), Some(6.0), Some(0.5), Some(2.0))
        );
        // Two hops, then the target's own override row.
        let rows = [
            ModelPrice {
                model_id: "my-grok".into(),
                map_to: Some("grok-latest".into()),
                ..Default::default()
            },
            ModelPrice {
                model_id: "grok-latest".into(),
                map_to: Some("grok-4.3".into()),
                ..Default::default()
            },
            ModelPrice {
                model_id: "grok-4.3".into(),
                output: Some(3.0),
                ..Default::default()
            },
        ];
        let p = native_model_price_with("my-grok", &rows).unwrap();
        assert_eq!(p.resolved_model, "grok-4.3");
        assert_eq!(p.long_context, Some(XAI_TIER));
        assert_eq!((p.price.input, p.price.output), (Some(1.25), Some(3.0)));
        // Without overrides the requested id is the resolved one.
        let p = native_model_price_with("grok-4.7", &[]).unwrap();
        assert_eq!(p.resolved_model, "grok-4.7");
        assert_eq!(p.long_context, Some(XAI_TIER));
        let p = native_model_price_with("claude-opus-5-5", &[]).unwrap();
        assert_eq!(p.long_context, None);
    }

    #[test]
    fn model_price_rows_are_validated_one_by_one() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        let v = serde_json::json!([
            {"model_id": "grok-4.7", "input": 3.0},
            {"model_id": "bad-negative", "output": -1.0},
            {"model_id": "bad-type", "input": "cheap"},
            {"model_id": "  ", "input": 1.0},
            "not a row",
            {"model_id": "gpt-6.2-sol", "map_to": "gpt-6.3-astra"}
        ]);
        store.put_kv(MODEL_PRICES_KEY, &v, 1).unwrap();
        let ids: Vec<String> = load_model_prices(&store)
            .into_iter()
            .map(|p| p.model_id)
            .collect();
        assert_eq!(ids, ["grok-4.7", "gpt-6.2-sol"]);
        assert!(model_price_is_valid(&ModelPrice {
            model_id: "m".into(),
            cache_read: Some(0.0),
            ..Default::default()
        }));
        assert!(!model_price_is_valid(&ModelPrice {
            model_id: "m".into(),
            input: Some(f64::INFINITY),
            ..Default::default()
        }));
        assert!(!model_price_is_valid(&ModelPrice {
            model_id: "m".into(),
            cache_write: Some(f64::NAN),
            ..Default::default()
        }));
    }

    #[test]
    fn model_prices_load_from_kv() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        assert!(load_model_prices(&store).is_empty());
        let rows = vec![ModelPrice {
            model_id: "grok-4.7".into(),
            input: Some(3.0),
            ..Default::default()
        }];
        store
            .put_kv(MODEL_PRICES_KEY, &serde_json::to_value(&rows).unwrap(), 1)
            .unwrap();
        assert_eq!(load_model_prices(&store), rows);
        store
            .put_kv(MODEL_PRICES_KEY, &serde_json::json!("not a list"), 2)
            .unwrap();
        assert!(load_model_prices(&store).is_empty());
    }

    #[test]
    fn reasoning_and_fast_mode_are_priced() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        let mut rep = store.usage_report(0).unwrap();
        let home = tempfile::tempdir().unwrap();
        let pdir = home.path().join(".claude/projects/-speed");
        fs::create_dir_all(&pdir).unwrap();
        let line = |id: &str, speed: &str| {
            format!(
                "{{\"type\":\"assistant\",\"timestamp\":\"2026-12-11T10:00:00Z\",\"message\":{{\"id\":\"{id}\",\"model\":\"claude-sonnet-4-5\",\"role\":\"assistant\",\"usage\":{{\"input_tokens\":1000000,\"output_tokens\":100000,\"reasoning_output_tokens\":40000,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0{speed}}}}}}}\n"
            )
        };
        fs::write(
            pdir.join("f.jsonl"),
            format!("{}{}", line("s1", ""), line("f1", ",\"speed\":\"fast\"")),
        )
        .unwrap();
        merge_claude_usage(&mut rep, home.path());
        let t = &rep.totals.tokens;
        assert_eq!(t.reasoning_tokens, 80_000);
        // Standard 4,5 $ ; fast 4,5 $ x 6 = 27 $ dont 22,5 $ de surcoût.
        assert!((t.fast_cost_usd - 27.0).abs() < 1e-6, "{}", t.fast_cost_usd);
        assert!((t.speed_premium_usd - 22.5).abs() < 1e-6);
        assert!((t.cost_usd - 31.5).abs() < 1e-6, "{}", t.cost_usd);
        assert_eq!(t.ultrafast_cost_usd, 0.0);
        assert_eq!(
            speed_index(&serde_json::json!({"message": {"usage": {"speed": "ultrafast"}}})),
            Some(1)
        );
        assert_eq!(speed_index(&serde_json::json!({"speed": "standard"})), None);
    }

    fn claude_line(id: &str, hour: &str, input: u64) -> String {
        format!(
            "{{\"type\":\"assistant\",\"timestamp\":\"2026-12-11T{hour}:00:00Z\",\"message\":{{\"id\":\"{id}\",\"model\":\"claude-haiku-4-5\",\"usage\":{{\"input_tokens\":{input},\"output_tokens\":1,\"speed\":\"fast\"}}}}}}\n"
        )
    }

    #[test]
    fn index_reads_only_appended_lines() {
        use std::io::Write;
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        let home = tempfile::tempdir().unwrap();
        let pdir = home.path().join(".claude/projects/-incr");
        fs::create_dir_all(&pdir).unwrap();
        let f = pdir.join("s.jsonl");
        // Deux blocs du même message : compté une fois.
        fs::write(
            &f,
            format!(
                "{}{}",
                claude_line("a", "10", 100),
                claude_line("a", "10", 100)
            ),
        )
        .unwrap();
        let total = |rep: &UsageReport| rep.totals.tokens.input_tokens;
        let mut rep = store.usage_report(0).unwrap();
        merge_claude_usage(&mut rep, home.path());
        assert_eq!(total(&rep), 100);

        // Ajout : un bloc de plus du message "a", un message neuf, une ligne pas encore finie.
        let appended = format!(
            "{}{}",
            claude_line("a", "10", 100),
            claude_line("b", "11", 20)
        );
        let partial = claude_line("c", "11", 7);
        let partial = &partial[..partial.len() - 5];
        let mut h = fs::OpenOptions::new().append(true).open(&f).unwrap();
        write!(h, "{appended}{partial}").unwrap();
        drop(h);
        let mut rep = store.usage_report(0).unwrap();
        merge_claude_usage(&mut rep, home.path());
        assert_eq!(total(&rep), 120);
        let scan = rep.agent_scan.clone().unwrap();
        assert_eq!(scan.files_scanned, 1);
        assert_eq!(scan.bytes_scanned, (appended.len() + partial.len()) as u64);

        // La ligne finit d'arriver : comptée une fois.
        let mut h = fs::OpenOptions::new().append(true).open(&f).unwrap();
        write!(h, "{}", &claude_line("c", "11", 7)[partial.len()..]).unwrap();
        drop(h);
        let mut rep = store.usage_report(0).unwrap();
        merge_claude_usage(&mut rep, home.path());
        assert_eq!(total(&rep), 127);
        assert!(rep.totals.tokens.fast_cost_usd > 0.0);

        // Fichier réécrit plus court : relu en entier.
        fs::write(&f, claude_line("z", "12", 5)).unwrap();
        let mut rep = store.usage_report(0).unwrap();
        merge_claude_usage(&mut rep, home.path());
        assert_eq!(total(&rep), 5);

        // Fichier supprimé : sorti de l'index.
        fs::remove_file(&f).unwrap();
        let mut rep = store.usage_report(0).unwrap();
        merge_claude_usage(&mut rep, home.path());
        assert_eq!(total(&rep), 0);
        assert!(!index().lock().files.contains_key(&f));
    }

    #[test]
    fn stored_index_round_trips_speed_tokens() {
        let mut t = TokenCounts {
            input_tokens: 3,
            output_tokens: 4,
            cache_read_tokens: 5,
            cache_write_tokens: 6,
            reasoning_tokens: 2,
            ..Default::default()
        };
        t.speed_tokens[0] = [3, 4, 5, 6];
        let mut buckets = FileBuckets::new();
        buckets.insert(
            ("2026-12-11T10".into(), "claude-opus-4-5".into()),
            (t.clone(), 2),
        );
        let cf = CachedFile {
            size: 10,
            mtime: 20,
            offset: 9,
            head: 7,
            tail_ids: vec!["x".into()],
            buckets,
        };
        let json = serde_json::to_string(&cf.to_stored(true)).unwrap();
        let back = CachedFile::from_stored(serde_json::from_str(&json).unwrap());
        assert_eq!(
            (back.size, back.mtime, back.offset, back.head),
            (10, 20, 9, 7)
        );
        assert_eq!(back.tail_ids, vec!["x".to_string()]);
        let (bt, n) = &back.buckets[&("2026-12-11T10".to_string(), "claude-opus-4-5".to_string())];
        assert_eq!(*n, 2);
        assert_eq!(bt.speed_tokens, t.speed_tokens);
        assert_eq!(bt.reasoning_tokens, 2);
        assert!(cf.to_stored(false).ids.is_empty());
    }

    fn codex_line(ts: &str, kind: &str, payload: &str) -> String {
        format!("{{\"timestamp\":\"{ts}\",\"type\":\"{kind}\",\"payload\":{payload}}}\n")
    }

    fn token_count(
        ts: &str,
        total: Option<(u64, u64, u64)>,
        last: Option<(u64, u64, u64)>,
    ) -> String {
        let u = |(i, c, o): (u64, u64, u64)| {
            format!(
                "{{\"input_tokens\":{i},\"cached_input_tokens\":{c},\"output_tokens\":{o},\"reasoning_output_tokens\":{},\"total_tokens\":{}}}",
                o / 2,
                i + o
            )
        };
        let mut info = Vec::new();
        if let Some(t) = total {
            info.push(format!("\"total_token_usage\":{}", u(t)));
        }
        if let Some(l) = last {
            info.push(format!("\"last_token_usage\":{}", u(l)));
        }
        codex_line(
            ts,
            "event_msg",
            &format!(
                "{{\"type\":\"token_count\",\"info\":{{{}}}}}",
                info.join(",")
            ),
        )
    }

    #[test]
    fn codex_sessions_count_cumulative_deltas_once() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        let home = tempfile::tempdir().unwrap();
        let codex = home.path().join(".codex");
        let sdir = codex.join("sessions/2026/12/12");
        fs::create_dir_all(&sdir).unwrap();
        let ctx = codex_line(
            "2026-12-12T09:00:00Z",
            "turn_context",
            "{\"model\":\"gpt-5-codex\"}",
        );
        // Événement sans modèle avant le premier turn_context : ignoré mais sert de base.
        let early = token_count("2026-12-12T08:59:00Z", Some((10, 0, 0)), Some((10, 0, 0)));
        let a = token_count(
            "2026-12-12T09:01:00Z",
            Some((1_010, 200, 100)),
            Some((1_000, 200, 100)),
        );
        // Même cumul répété : ne compte rien de plus.
        let a2 = token_count(
            "2026-12-12T09:01:01Z",
            Some((1_010, 200, 100)),
            Some((1_000, 200, 100)),
        );
        let b = token_count(
            "2026-12-12T10:00:00Z",
            Some((3_010, 1_200, 300)),
            Some((2_000, 1_000, 200)),
        );
        fs::write(
            sdir.join("rollout-1.jsonl"),
            format!("{early}{ctx}{a}{a2}{b}"),
        )
        .unwrap();

        // Session dupliquée : historique recopié (avant session_meta) non recompté.
        let fork = format!(
            "{}{}{}{}{}",
            codex_line(
                "2026-12-12T11:00:00Z",
                "session_meta",
                "{\"id\":\"f\",\"forked_from_id\":\"p\"}"
            ),
            ctx,
            a,
            b,
            token_count(
                "2026-12-12T11:05:00Z",
                Some((3_510, 1_200, 350)),
                Some((500, 0, 50))
            ),
        );
        fs::create_dir_all(codex.join("archived_sessions")).unwrap();
        fs::write(codex.join("archived_sessions/rollout-2.jsonl"), fork).unwrap();

        // Versions récentes : token_usage_record par requête, dédupliqué par response_id.
        let rec = |rid: &str| {
            codex_line(
                "2026-12-12T12:00:00Z",
                "token_usage_record",
                &format!(
                    "{{\"response_id\":\"{rid}\",\"usage\":{{\"input_tokens\":100,\"cached_input_tokens\":0,\"output_tokens\":10}}}}"
                ),
            )
        };
        let ctx_mini = codex_line(
            "2026-12-12T12:00:00Z",
            "turn_context",
            "{\"model\":\"gpt-5-mini\"}",
        );
        let ledger_tc = token_count(
            "2026-12-12T12:00:01Z",
            Some((200, 0, 20)),
            Some((100, 0, 10)),
        );
        fs::write(
            sdir.join("rollout-3.jsonl"),
            format!(
                "{ctx_mini}{}{}{}{ledger_tc}",
                rec("r1"),
                rec("r1"),
                rec("r2")
            ),
        )
        .unwrap();

        let mut rep = store.usage_report(0).unwrap();
        merge_agent_usage(&mut rep, home.path(), &codex, &[]);
        let codex5 = rep
            .by_model
            .iter()
            .find(|m| m.model == "gpt-5-codex")
            .unwrap();
        assert_eq!(codex5.source, "codex");
        // Session 1 : 3000 d'entrée (dont 1200 en cache) et 300 de sortie. Fork : +500 / +50.
        assert_eq!(codex5.tokens.input_tokens, (3_000 - 1_200) + 500);
        assert_eq!(codex5.tokens.cache_read_tokens, 1_200);
        assert_eq!(codex5.tokens.output_tokens, 350);
        assert_eq!(codex5.tokens.reasoning_tokens, 175);
        assert_eq!(codex5.price_source, "automatic");
        // 2300 x 1,25 + 1200 x 0,125 + 350 x 10, par million.
        let want = (2_300.0 * 1.25 + 1_200.0 * 0.125 + 350.0 * 10.0) / 1e6;
        assert!(
            (codex5.tokens.cost_usd - want).abs() < 1e-9,
            "{}",
            codex5.tokens.cost_usd
        );
        let mini = rep
            .by_model
            .iter()
            .find(|m| m.model == "gpt-5-mini")
            .unwrap();
        assert_eq!(mini.tokens.input_tokens, 200);
        assert_eq!(mini.tokens.output_tokens, 20);
        assert_eq!(mini.messages, 2);
        let day = rep.by_day.iter().find(|d| d.day == "2026-12-12").unwrap();
        assert_eq!(day.sources.len(), 1);
        assert_eq!(day.sources["codex"].total_tokens, 3_000 + 350 + 500 + 220);
        assert!(
            rep.by_hour
                .iter()
                .any(|h| h.hour == "2026-12-12T10" && h.sources.contains_key("codex"))
        );
    }

    #[test]
    fn claude_and_codex_split_per_source() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        let home = tempfile::tempdir().unwrap();
        let pdir = home.path().join(".claude/projects/-both");
        fs::create_dir_all(&pdir).unwrap();
        fs::write(
            pdir.join("c.jsonl"),
            "{\"type\":\"assistant\",\"timestamp\":\"2026-12-13T10:00:00Z\",\"message\":{\"id\":\"x\",\"model\":\"claude-opus-4-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n",
        )
        .unwrap();
        let codex = home.path().join(".codex");
        let sdir = codex.join("sessions/2026/12/13");
        fs::create_dir_all(&sdir).unwrap();
        fs::write(
            sdir.join("rollout.jsonl"),
            format!(
                "{}{}",
                codex_line(
                    "2026-12-13T10:00:00Z",
                    "turn_context",
                    "{\"model\":\"gpt-5.2\"}"
                ),
                token_count("2026-12-13T10:00:01Z", Some((40, 0, 4)), None)
            ),
        )
        .unwrap();
        let mut rep = store.usage_report(0).unwrap();
        merge_agent_usage(&mut rep, home.path(), &codex, &[]);
        let d = rep.by_day.iter().find(|d| d.day == "2026-12-13").unwrap();
        assert_eq!(d.sources["claude"].total_tokens, 15);
        assert_eq!(d.sources["codex"].total_tokens, 44);
        assert_eq!(rep.totals.tokens.input_tokens, 50);
        assert_eq!(rep.agent_scan.as_ref().unwrap().files_scanned, 2);
        assert_eq!(
            effective_rates("gpt-5.2", &[]),
            ((1.75, 14.0, 0.175, 1.75), "automatic")
        );
        assert_eq!(effective_rates("gpt-5.1-codex-mini", &[]).0.0, 0.25);
        assert_eq!(effective_rates("totally-unknown", &[]).1, "unpriced");
    }

    #[test]
    fn civil_day_is_correct() {
        assert_eq!(day_from_ms(0), "1970-01-01");
        assert_eq!(day_from_ms(1_765_500_000_000), "2025-12-12");
        assert_eq!(day_from_ms(951_782_400_000), "2000-02-29");
    }

    #[test]
    fn empty_store_report_and_claude_logs_merge() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        let mut rep = store.usage_report(0).unwrap();
        assert_eq!(rep.totals.messages, 0);

        let home = tempfile::tempdir().unwrap();
        let pdir = home.path().join(".claude/projects/-x");
        fs::create_dir_all(&pdir).unwrap();
        let line = |id: &str| {
            format!(
                "{{\"type\":\"assistant\",\"timestamp\":\"2026-12-10T10:00:00Z\",\"message\":{{\"id\":\"{id}\",\"model\":\"claude-sonnet-4-5\",\"role\":\"assistant\",\"usage\":{{\"input_tokens\":1000000,\"output_tokens\":100000,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}}}}}\n"
            )
        };
        // m1 répété (deux blocs de contenu), m2 distinct.
        fs::write(
            pdir.join("s.jsonl"),
            format!("{}{}{}", line("m1"), line("m1"), line("m2")),
        )
        .unwrap();
        merge_claude_usage(&mut rep, home.path());
        assert_eq!(rep.totals.tokens.input_tokens, 2_000_000);
        assert_eq!(rep.totals.tokens.output_tokens, 200_000);
        // 2 x (3 $ + 1,5 $)
        assert!((rep.totals.tokens.cost_usd - 9.0).abs() < 1e-6);
        assert_eq!(rep.by_day.len(), 1);
        assert_eq!(rep.by_day[0].day, "2026-12-10");
        let m = rep.by_model.iter().find(|m| m.source == "claude").unwrap();
        assert_eq!(m.messages, 2);
        // Second passage : servi par le cache.
        let mut rep2 = store.usage_report(0).unwrap();
        merge_claude_usage(&mut rep2, home.path());
        assert_eq!(rep2.agent_scan.unwrap().files_cached, 1);
        assert_eq!(rep2.totals.tokens.input_tokens, 2_000_000);
        assert_eq!(rep2.by_hour.len(), 1);
        assert_eq!(rep2.by_hour[0].hour, "2026-12-10T10");
        assert_eq!(m.price_source, "automatic");
        assert_eq!(m.rates, Some([3.0, 15.0, 0.3, 3.75]));

        // Prix personnalisé : 10 $ par million en entrée, sortie automatique (15 $).
        let prices = vec![ModelPrice {
            model_id: "claude-sonnet-4-5".into(),
            input: Some(10.0),
            ..Default::default()
        }];
        let mut rep3 = store.usage_report(0).unwrap();
        merge_claude_usage_with_prices(&mut rep3, home.path(), &prices);
        // 2 x (10 $ + 1,5 $)
        assert!((rep3.totals.tokens.cost_usd - 23.0).abs() < 1e-6);
        let m3 = rep3.by_model.iter().find(|m| m.source == "claude").unwrap();
        assert_eq!(m3.price_source, "custom");
    }

    #[test]
    fn model_price_mapping_follows_target_without_cycles() {
        let prices = vec![
            ModelPrice {
                model_id: "my-model".into(),
                map_to: Some("claude-opus-4-5".into()),
                ..Default::default()
            },
            ModelPrice {
                model_id: "a".into(),
                map_to: Some("b".into()),
                ..Default::default()
            },
            ModelPrice {
                model_id: "b".into(),
                map_to: Some("a".into()),
                ..Default::default()
            },
        ];
        assert_eq!(
            effective_rates("my-model", &prices),
            ((5.0, 25.0, 0.5, 6.25), "custom")
        );
        assert_eq!(effective_rates("unknown-x", &prices).1, "unpriced");
        // Boucle a -> b -> a : s'arrête, prix inconnus mais source personnalisée.
        assert_eq!(effective_rates("a", &prices).1, "custom");
        assert_eq!(hour_from_ms(1_765_500_000_000), "2025-12-12T00");
    }

    #[test]
    fn hour_keys_round_trip_and_map_to_local_days() {
        for ms in [0, 951_782_400_000, 1_765_500_000_000, 1_797_300_000_000] {
            let h = hour_from_ms(ms);
            assert_eq!(
                hour_key_ms(&h),
                Some(ms.div_euclid(3_600_000) * 3_600_000),
                "{h}"
            );
        }
        assert_eq!(hour_key_ms("bad"), None);
        // 2026-12-15T03 UTC est encore le 14 en Californie (UTC-8), déjà le 15 à Paris.
        let ms = hour_key_ms("2026-12-15T03").unwrap();
        assert_eq!(local_day_from_ms(ms, -480), "2026-12-14");
        assert_eq!(local_day_from_ms(ms, 60), "2026-12-15");
    }

    #[test]
    fn compressed_codex_sessions_count_in_local_days() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        let home = tempfile::tempdir().unwrap();
        let codex = home.path().join(".codex");
        let sdir = codex.join("sessions/2026/12/14");
        fs::create_dir_all(&sdir).unwrap();
        let body = format!(
            "{}{}",
            codex_line(
                "2026-12-15T03:00:00Z",
                "turn_context",
                "{\"model\":\"gpt-5-codex\"}"
            ),
            token_count(
                "2026-12-15T03:10:00Z",
                Some((1_000, 0, 100)),
                Some((1_000, 0, 100))
            ),
        );
        let packed = zstd::stream::encode_all(body.as_bytes(), 3).unwrap();
        fs::write(sdir.join("rollout-z.jsonl.zst"), packed).unwrap();
        // Fichier compressé hors du motif des sessions : ignoré.
        fs::write(sdir.join("other.jsonl.zst"), b"garbage").unwrap();
        let mut rep = store.usage_report_tz(0, -480).unwrap();
        merge_agent_usage(&mut rep, home.path(), &codex, &[]);
        let m = rep.by_model.iter().find(|m| m.source == "codex").unwrap();
        assert_eq!(m.tokens.input_tokens, 1_000);
        assert_eq!(m.tokens.output_tokens, 100);
        let days: Vec<&str> = rep.by_day.iter().map(|d| d.day.as_str()).collect();
        assert_eq!(days, vec!["2026-12-14"]);
        assert_eq!(rep.tz_offset_min, -480);
    }
}
