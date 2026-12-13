//! Page /usage : statistiques d'utilisation agrégées.
//! - Fondation : threads, messages, runs, lignes modifiées (tirés de la base locale).
//! - Agents (option "Also show my usage stats") : tokens et coût estimé lus dans les
//!   journaux Claude Code (`~/.claude/projects/**/*.jsonl`), en lecture seule, avec cache.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::UNIX_EPOCH;

use fondation_protocol::{Project, ThreadSummary, TurnItem, TurnItemKind};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{FondationStore, StoreError};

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
        for k in 0..2 {
            let st = &self.speed_tokens[k];
            let part = TokenCounts { input_tokens: st[0], output_tokens: st[1], cache_read_tokens: st[2], cache_write_tokens: st[3], ..Default::default() };
            fast[k] = cost_with(r, &part);
        }
        self.fast_cost_usd = fast[0] * SPEED_MULTIPLIERS[0];
        self.ultrafast_cost_usd = fast[1] * SPEED_MULTIPLIERS[1];
        self.speed_premium_usd = fast[0] * (SPEED_MULTIPLIERS[0] - 1.0) + fast[1] * (SPEED_MULTIPLIERS[1] - 1.0);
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
}

/// Une heure UTC ("AAAA-MM-JJTHH"), pour la vue "Past 24h" (graphique et ventilation horaires).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct HourUsage {
    pub hour: String,
    pub messages: u64,
    #[serde(flatten)]
    pub tokens: TokenCounts,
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
    /// "fondation" (threads de l'app) ou "claude" (journaux Claude Code)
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
    pub agent_scan: Option<AgentScanInfo>,
}

/// Heure UTC "AAAA-MM-JJTHH" depuis des millisecondes epoch.
pub fn hour_from_ms(ms: i64) -> String {
    format!("{}T{:02}", day_from_ms(ms), ms.rem_euclid(86_400_000) / 3_600_000)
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
    if m.contains("opus") {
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
    } else {
        (0.0, 0.0, 0.0, 0.0)
    }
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

impl FondationStore {
    /// Statistiques Fondation depuis `since_ms` (threads, messages utilisateur, runs, lignes).
    pub fn usage_report(&self, since_ms: i64) -> Result<UsageReport, StoreError> {
        let conn = self.conn.lock();
        let mut projects: HashMap<String, String> = HashMap::new();
        {
            let mut stmt = conn.prepare("SELECT payload FROM proj_projects")?;
            for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                let p: Project = rmp_serde::from_slice(&r?)?;
                projects.insert(p.id, p.name);
            }
        }
        let mut threads: HashMap<String, ThreadSummary> = HashMap::new();
        {
            let mut stmt = conn.prepare("SELECT payload FROM proj_threads")?;
            for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                if let Ok(t) = rmp_serde::from_slice::<ThreadSummary>(&r?) {
                    threads.insert(t.id.clone(), t);
                }
            }
        }

        let mut by_day: BTreeMap<String, DayUsage> = BTreeMap::new();
        let mut by_hour: BTreeMap<String, HourUsage> = BTreeMap::new();
        let mut by_model: HashMap<(String, String), (HashSet<String>, u64)> = HashMap::new();
        let mut by_project: HashMap<String, (HashSet<String>, u64)> = HashMap::new();
        let mut runs_seen: HashSet<String> = HashSet::new();
        let mut active_threads: HashSet<String> = HashSet::new();
        let mut totals = UsageTotals::default();
        {
            let mut stmt =
                conn.prepare("SELECT payload FROM proj_turn_items WHERE updated_at >= ?1")?;
            for r in stmt.query_map([since_ms], |r| r.get::<_, Vec<u8>>(0))? {
                let Ok(item) = rmp_serde::from_slice::<TurnItem>(&r?) else {
                    continue;
                };
                if item.created_at_ms < since_ms {
                    continue;
                }
                let day = day_from_ms(item.created_at_ms);
                let du = by_day.entry(day.clone()).or_insert_with(|| DayUsage {
                    day,
                    ..Default::default()
                });
                if runs_seen.insert(item.run_id.clone()) {
                    du.runs += 1;
                    totals.runs += 1;
                }
                if matches!(item.kind, TurnItemKind::UserMessage { .. }) {
                    let hour = hour_from_ms(item.created_at_ms);
                    by_hour
                        .entry(hour.clone())
                        .or_insert_with(|| HourUsage { hour, ..Default::default() })
                        .messages += 1;
                    du.messages += 1;
                    totals.messages += 1;
                    active_threads.insert(item.thread_id.clone());
                    if let Some(t) = threads.get(&item.thread_id) {
                        let key = (
                            t.provider_instance_id.clone(),
                            t.model_id.clone().unwrap_or_else(|| "default".into()),
                        );
                        let e = by_model.entry(key).or_default();
                        e.0.insert(t.id.clone());
                        e.1 += 1;
                        let p = by_project.entry(t.project_id.clone()).or_default();
                        p.0.insert(t.id.clone());
                        p.1 += 1;
                    }
                }
            }
        }
        {
            let mut stmt = conn.prepare(
                "SELECT COALESCE(SUM(added),0), COALESCE(SUM(removed),0) FROM checkpoints WHERE created_at >= ?1",
            )?;
            let (a, r): (i64, i64) = stmt.query_row([since_ms], |r| Ok((r.get(0)?, r.get(1)?)))?;
            totals.lines_added = a.max(0) as u64;
            totals.lines_removed = r.max(0) as u64;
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
        models.sort_by(|a, b| b.messages.cmp(&a.messages));
        let mut projs: Vec<ProjectUsage> = by_project
            .into_iter()
            .map(|(pid, (ts, msgs))| ProjectUsage {
                name: projects.get(&pid).cloned().unwrap_or_else(|| pid.clone()),
                project_id: pid,
                threads: ts.len() as u64,
                messages: msgs,
            })
            .collect();
        projs.sort_by(|a, b| b.messages.cmp(&a.messages));

        Ok(UsageReport {
            since_ms,
            since_day: day_from_ms(since_ms),
            totals,
            by_day: by_day.into_values().collect(),
            by_hour: by_hour.into_values().collect(),
            by_model: models,
            by_project: projs,
            agent_scan: None,
        })
    }
}

// ── Journaux Claude Code ──

/// Agrégat d'un fichier : (heure "AAAA-MM-JJTHH", modèle) vers tokens.
type FileBuckets = HashMap<(String, String), (TokenCounts, u64)>;

struct CachedFile {
    size: u64,
    mtime: i64,
    buckets: FileBuckets,
}

fn cache() -> &'static Mutex<HashMap<PathBuf, CachedFile>> {
    static C: OnceLock<Mutex<HashMap<PathBuf, CachedFile>>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(HashMap::new()))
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
        } else if p.extension().and_then(|x| x.to_str()) == Some("jsonl") {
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

/// Parse un journal : une ligne par bloc de contenu, même `message.id` répété, on déduplique.
fn parse_claude_file(path: &Path) -> FileBuckets {
    let mut buckets: FileBuckets = HashMap::new();
    let Ok(f) = fs::File::open(path) else {
        return buckets;
    };
    let mut reader = BufReader::with_capacity(1 << 16, f);
    let mut seen: HashSet<String> = HashSet::new();
    let mut buf = Vec::new();
    loop {
        buf.clear();
        match reader.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        // Filtre rapide avant tout parse JSON.
        if !contains(&buf, b"\"usage\"") || !contains(&buf, b"\"assistant\"") {
            continue;
        }
        let Ok(v) = serde_json::from_slice::<Value>(&buf) else {
            continue;
        };
        let Some(msg) = v.get("message") else { continue };
        let Some(usage) = msg.get("usage") else { continue };
        let id = msg
            .get("id")
            .and_then(Value::as_str)
            .or_else(|| v.get("requestId").and_then(Value::as_str))
            .unwrap_or_default();
        if !id.is_empty() && !seen.insert(id.to_string()) {
            continue;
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
            t.speed_tokens[k] = [t.input_tokens, t.output_tokens, t.cache_read_tokens, t.cache_write_tokens];
        }
        let e = buckets.entry((day, model)).or_default();
        e.0.add(&t);
        e.1 += 1;
    }
    buckets
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

/// Ajoute au rapport les tokens Claude Code depuis `since_ms`, lus sous `home/.claude/projects`.
/// Les fichiers inchangés (taille + mtime) sortent du cache mémoire.
pub fn merge_claude_usage(report: &mut UsageReport, home: &Path) {
    merge_claude_usage_with_prices(report, home, &[]);
}

/// Comme `merge_claude_usage`, avec les prix personnalisés de la page Usage ("Model prices").
pub fn merge_claude_usage_with_prices(report: &mut UsageReport, home: &Path, prices: &[ModelPrice]) {
    let since_ms = report.since_ms;
    // Filtre à l'heure : "Past 24h" est une fenêtre glissante de 24 heures, comme T3.
    let since_hour = hour_from_ms(since_ms);
    let mut files = Vec::new();
    collect_jsonl(&home.join(".claude/projects"), 4, since_ms, &mut files);

    let mut info = AgentScanInfo::default();
    let mut todo: Vec<(PathBuf, u64, i64)> = Vec::new();
    {
        let c = cache().lock();
        for (p, size, mtime) in &files {
            match c.get(p) {
                Some(cf) if cf.size == *size && cf.mtime == *mtime => info.files_cached += 1,
                _ => todo.push((p.clone(), *size, *mtime)),
            }
        }
    }
    info.files_scanned = todo.len() as u64;
    info.bytes_scanned = todo.iter().map(|t| t.1).sum();

    // Parse parallèle, 8 workers.
    let workers = 8.min(todo.len().max(1));
    let chunks: Vec<Vec<(PathBuf, u64, i64)>> = (0..workers)
        .map(|w| todo.iter().skip(w).step_by(workers).cloned().collect())
        .collect();
    let parsed: Vec<(PathBuf, CachedFile)> = std::thread::scope(|s| {
        let handles: Vec<_> = chunks
            .into_iter()
            .map(|chunk| {
                s.spawn(move || {
                    chunk
                        .into_iter()
                        .map(|(p, size, mtime)| {
                            let buckets = parse_claude_file(&p);
                            (p, CachedFile { size, mtime, buckets })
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

    let mut c = cache().lock();
    for (p, cf) in parsed {
        c.insert(p, cf);
    }

    let mut day_tokens: BTreeMap<String, TokenCounts> = BTreeMap::new();
    let mut hour_tokens: BTreeMap<String, (TokenCounts, u64)> = BTreeMap::new();
    let mut model_tokens: HashMap<String, (TokenCounts, u64)> = HashMap::new();
    let mut rates_of: HashMap<String, ((f64, f64, f64, f64), &'static str)> = HashMap::new();
    for (p, _, _) in &files {
        let Some(cf) = c.get(p) else { continue };
        for ((hour, model), (t, msgs)) in &cf.buckets {
            let day = &hour[..10];
            if hour.as_str() < since_hour.as_str() {
                continue;
            }
            let rates = *rates_of
                .entry(model.clone())
                .or_insert_with(|| effective_rates(model, prices));
            let mut t = t.clone();
            t.price(rates.0);
            day_tokens.entry(day.to_string()).or_default().add(&t);
            let h = hour_tokens.entry(hour.clone()).or_default();
            h.0.add(&t);
            h.1 += msgs;
            let e = model_tokens.entry(model.clone()).or_default();
            e.0.add(&t);
            e.1 += msgs;
        }
    }
    drop(c);

    for (day, t) in day_tokens {
        report.totals.tokens.add(&t);
        match report.by_day.iter_mut().find(|d| d.day == day) {
            Some(d) => d.tokens.add(&t),
            None => report.by_day.push(DayUsage {
                day,
                tokens: t,
                ..Default::default()
            }),
        }
    }
    report.by_day.sort_by(|a, b| a.day.cmp(&b.day));
    for (hour, (t, msgs)) in hour_tokens {
        match report.by_hour.iter_mut().find(|h| h.hour == hour) {
            Some(h) => h.tokens.add(&t),
            None => report.by_hour.push(HourUsage {
                hour,
                messages: msgs,
                tokens: t,
            }),
        }
    }
    report.by_hour.sort_by(|a, b| a.hour.cmp(&b.hour));
    let mut extra: Vec<ModelUsage> = model_tokens
        .into_iter()
        .map(|(model, (tokens, msgs))| ModelUsage {
            source: "claude".into(),
            provider: "claude".into(),
            rates: rates_of.get(&model).map(|r| [r.0 .0, r.0 .1, r.0 .2, r.0 .3]),
            price_source: rates_of.get(&model).map(|r| r.1.to_string()).unwrap_or_default(),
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
    fn reasoning_and_fast_mode_are_priced() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        let mut rep = store.usage_report(0).unwrap();
        let home = tempfile::tempdir().unwrap();
        let pdir = home.path().join(".claude/projects/-speed");
        fs::create_dir_all(&pdir).unwrap();
        let line = |id: &str, speed: &str| {
            format!(
                "{{\"type\":\"assistant\",\"timestamp\":\"2026-12-11T10:00:00Z\",\"message\":{{\"id\":\"{id}\",\"model\":\"claude-sonnet-4-5\",\"role\":\"assistant\",\"usage\":{{\"input_tokens\":1000000,\"output_tokens\":100000,\"reasoning_output_tokens\":40000,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0{speed}}}}}}}\n"
            )
        };
        fs::write(pdir.join("f.jsonl"), format!("{}{}", line("s1", ""), line("f1", ",\"speed\":\"fast\""))).unwrap();
        merge_claude_usage(&mut rep, home.path());
        let t = &rep.totals.tokens;
        assert_eq!(t.reasoning_tokens, 80_000);
        // Standard 4,5 $ ; fast 4,5 $ x 6 = 27 $ dont 22,5 $ de surcoût.
        assert!((t.fast_cost_usd - 27.0).abs() < 1e-6, "{}", t.fast_cost_usd);
        assert!((t.speed_premium_usd - 22.5).abs() < 1e-6);
        assert!((t.cost_usd - 31.5).abs() < 1e-6, "{}", t.cost_usd);
        assert_eq!(t.ultrafast_cost_usd, 0.0);
        assert_eq!(speed_index(&serde_json::json!({"message": {"usage": {"speed": "ultrafast"}}})), Some(1));
        assert_eq!(speed_index(&serde_json::json!({"speed": "standard"})), None);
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
        let store = FondationStore::open(dir.path()).unwrap();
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
        fs::write(pdir.join("s.jsonl"), format!("{}{}{}", line("m1"), line("m1"), line("m2"))).unwrap();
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
            ModelPrice { model_id: "my-model".into(), map_to: Some("claude-opus-4-5".into()), ..Default::default() },
            ModelPrice { model_id: "a".into(), map_to: Some("b".into()), ..Default::default() },
            ModelPrice { model_id: "b".into(), map_to: Some("a".into()), ..Default::default() },
        ];
        assert_eq!(effective_rates("my-model", &prices), ((5.0, 25.0, 0.5, 6.25), "custom"));
        assert_eq!(effective_rates("unknown-x", &prices).1, "unpriced");
        // Boucle a -> b -> a : s'arrête, prix inconnus mais source personnalisée.
        assert_eq!(effective_rates("a", &prices).1, "custom");
        assert_eq!(hour_from_ms(1_765_500_000_000), "2025-12-12T00");
    }
}
