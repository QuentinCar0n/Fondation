//! Cache des rapports d'usage avec journaux d'agents (page Usage), comme
//! `usage-summary-cache-v1.json` de T3 : la page reçoit tout de suite le dernier rapport,
//! puis le daemon le recalcule en arrière-plan (stale-while-revalidate). Les rapports sont
//! gardés sur disque pour que la première ouverture après un redémarrage soit instantanée.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use fondation_store::FondationStore;
use fondation_usage::UsageReports;
use fondation_usage::scan::{self as usage, UsageReport};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

use crate::now_ms;

pub const SUMMARY_FILE: &str = "usage-summary-cache-v1.json";
pub const SCAN_FILE: &str = "usage-scan-cache-v1.json";
/// Un rapport plus jeune n'est pas recalculé.
const FRESH_MS: i64 = 15_000;
/// Fenêtre préchauffée au démarrage (90 jours de la page, plus une marge comme T3).
const PREWARM_DAYS: i64 = 92;

#[derive(Clone, Serialize, Deserialize)]
struct Entry {
    home: String,
    days: i64,
    prices: u64,
    /// Fuseau du client (minutes à l'est d'UTC) : jours locaux du rapport.
    #[serde(default)]
    tz: i32,
    generated_ms: i64,
    report: UsageReport,
}

#[derive(Default)]
struct Cache {
    entries: HashMap<String, Entry>,
    loaded: HashSet<PathBuf>,
    inflight: HashSet<String>,
}

#[derive(Serialize, Deserialize)]
struct Stored {
    version: u32,
    entries: Vec<Entry>,
}

fn cache() -> &'static Mutex<Cache> {
    static C: OnceLock<Mutex<Cache>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(Cache::default()))
}

fn key(data_dir: &Path, home: &str, days: i64, prices: u64, tz: i32) -> String {
    format!("{}|{home}|{days}|{prices:x}|{tz}", data_dir.display())
}

fn fnv(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf2_9ce4_8422_2325u64, |h, b| {
        (h ^ u64::from(*b)).wrapping_mul(0x0100_0000_01b3)
    })
}

/// Début de la fenêtre de `days` jours : jour courant du client inclus (minuit local pour un
/// fuseau à `tz` minutes d'UTC), ou les 24 dernières heures pleines pour "Past 24h", comme T3.
pub fn since_ms_for(days: i64, tz: i32) -> i64 {
    since_ms_at(now_ms(), days, tz)
}

fn since_ms_at(now: i64, days: i64, tz: i32) -> i64 {
    if days == 1 {
        (now - 23 * 3_600_000).div_euclid(3_600_000) * 3_600_000
    } else {
        let off = i64::from(tz) * 60_000;
        (now + off).div_euclid(86_400_000) * 86_400_000 - (days - 1) * 86_400_000 - off
    }
}

/// Fuseau accepté : de UTC-14 h à UTC+14 h.
pub fn clamp_tz(tz: Option<i32>) -> i32 {
    tz.unwrap_or(0).clamp(-14 * 60, 14 * 60)
}

/// Comptes Claude des instances de provider (`CLAUDE_CONFIG_DIR=` dans leurs arguments) : leurs
/// journaux comptent aussi. Sans cela, un thread lancé sur un second compte restait à $0.
fn sync_claude_accounts(store: &FondationStore) {
    let dirs = store
        .list_provider_configs()
        .unwrap_or_default()
        .iter()
        .filter(|c| c.driver_kind == "claude")
        .filter_map(|c| fondation_providers::claude_config_dir_from_args(&c.args))
        .collect();
    usage::set_extra_claude_dirs(dirs);
}

/// Rapport complet (base locale + journaux d'agents), calculé maintenant.
pub fn compute(
    store: &FondationStore,
    home: &Path,
    days: i64,
    tz: i32,
) -> Result<UsageReport, String> {
    let mut rep = store
        .usage_report_tz(since_ms_for(days, tz), tz)
        .map_err(|e| e.to_string())?;
    sync_claude_accounts(store);
    usage::merge_claude_usage_with_prices(&mut rep, home, &crate::usage_prices::load_prices(store));
    Ok(rep)
}

fn ensure_loaded(c: &mut Cache, data_dir: &Path) {
    if !c.loaded.insert(data_dir.to_path_buf()) {
        return;
    }
    let Ok(bytes) = std::fs::read(data_dir.join(SUMMARY_FILE)) else {
        return;
    };
    let Ok(stored) = serde_json::from_slice::<Stored>(&bytes) else {
        return;
    };
    if stored.version != 1 {
        return;
    }
    for e in stored.entries {
        c.entries
            .entry(key(data_dir, &e.home, e.days, e.prices, e.tz))
            .or_insert(e);
    }
}

fn persist(c: &Cache, data_dir: &Path) {
    let prefix = format!("{}|", data_dir.display());
    let entries: Vec<Entry> = c
        .entries
        .iter()
        .filter(|(k, _)| k.starts_with(&prefix))
        .map(|(_, e)| e.clone())
        .collect();
    let Ok(bytes) = serde_json::to_vec(&Stored {
        version: 1,
        entries,
    }) else {
        return;
    };
    let path = data_dir.join(SUMMARY_FILE);
    let tmp = path.with_extension("json.tmp");
    if std::fs::write(&tmp, bytes).is_ok() {
        let _ = std::fs::rename(&tmp, &path);
    }
}

/// Recalcule un rapport et le range dans le cache (appel bloquant).
fn refresh(
    store: &FondationStore,
    home: &Path,
    days: i64,
    prices: u64,
    tz: i32,
    k: &str,
) -> Result<UsageReport, String> {
    let res = compute(store, home, days, tz);
    let mut c = cache().lock();
    c.inflight.remove(k);
    let rep = res?;
    c.entries.insert(
        k.to_string(),
        Entry {
            home: home.to_string_lossy().into_owned(),
            days,
            prices,
            tz,
            generated_ms: now_ms(),
            report: rep.clone(),
        },
    );
    persist(&c, store.data_dir());
    Ok(rep)
}

fn spawn_refresh(
    store: Arc<FondationStore>,
    home: PathBuf,
    days: i64,
    prices: u64,
    tz: i32,
    k: String,
) {
    tokio::task::spawn_blocking(move || {
        if let Err(e) = refresh(&store, &home, days, prices, tz, &k) {
            tracing::warn!(error = %e, "usage_summary_refresh_failed");
        }
    });
}

/// Rapport avec journaux d'agents : servi depuis le cache dès qu'il existe (et recalculé en
/// arrière-plan s'il a plus de 15 s ou si la fenêtre a bougé). Sans cache, `progress` renvoie
/// tout de suite un rapport `pending` avec l'avancement du balayage ; sinon on attend le calcul.
pub async fn agent_usage(
    store: Arc<FondationStore>,
    home: PathBuf,
    days: i64,
    tz: i32,
    progress: bool,
) -> Result<UsageReport, String> {
    let prices_json =
        serde_json::to_vec(&crate::usage_prices::load_prices(&store)).unwrap_or_default();
    let prices = fnv(&prices_json);
    let home_s = home.to_string_lossy().into_owned();
    let k = key(store.data_dir(), &home_s, days, prices, tz);
    let since = since_ms_for(days, tz);
    // `refreshing` is read under the same lock as the staleness check: read after the spawn,
    // a fast refresh could already have ended and the stale report would claim to be current.
    let (cached, start, refreshing) = {
        let mut c = cache().lock();
        ensure_loaded(&mut c, store.data_dir());
        let cached = c.entries.get(&k).cloned();
        let stale = cached
            .as_ref()
            .is_none_or(|e| now_ms() - e.generated_ms > FRESH_MS || e.report.since_ms != since);
        let start = stale && (cached.is_some() || progress) && c.inflight.insert(k.clone());
        let refreshing = start || c.inflight.contains(&k);
        (cached, start, refreshing)
    };
    if start {
        spawn_refresh(
            Arc::clone(&store),
            home.clone(),
            days,
            prices,
            tz,
            k.clone(),
        );
    }
    if let Some(e) = cached {
        let mut rep = e.report;
        rep.generated_at_ms = Some(e.generated_ms);
        rep.refreshing = refreshing;
        rep.progress = if refreshing {
            usage::scan_progress()
        } else {
            None
        };
        return Ok(rep);
    }
    if progress {
        return Ok(UsageReport {
            since_ms: since,
            since_day: usage::local_day_from_ms(since, tz),
            tz_offset_min: tz,
            pending: true,
            refreshing: true,
            progress: Some(usage::scan_progress().unwrap_or_default()),
            ..Default::default()
        });
    }
    // Premier calcul sans suivi : on attend (le verrou de balayage partage le travail en cours).
    {
        cache().lock().inflight.insert(k.clone());
    }
    let mut rep = tokio::task::spawn_blocking(move || refresh(&store, &home, days, prices, tz, &k))
        .await
        .map_err(|e| e.to_string())??;
    rep.generated_at_ms = Some(now_ms());
    Ok(rep)
}

/// Au démarrage du daemon : si la page Usage a déjà lu les journaux d'agents (index ou rapports
/// sur disque, donc accord donné), préchauffe l'index puis recalcule les rapports gardés.
pub fn spawn_prewarm(store: Arc<FondationStore>, home: PathBuf) {
    let data_dir = store.data_dir().to_path_buf();
    if !data_dir.join(SCAN_FILE).exists() && !data_dir.join(SUMMARY_FILE).exists() {
        return;
    }
    let spawned = std::thread::Builder::new()
        .name("usage-prewarm".into())
        .spawn(move || {
            let t0 = std::time::Instant::now();
            let keys: Vec<(String, i64, u64, i32)> = {
                let mut c = cache().lock();
                ensure_loaded(&mut c, &data_dir);
                let home_s = home.to_string_lossy();
                let prefix = format!("{}|", data_dir.display());
                c.entries
                    .iter()
                    .filter(|(k, e)| k.starts_with(&prefix) && e.home == home_s)
                    .map(|(k, e)| (k.clone(), e.days, e.prices, e.tz))
                    .collect()
            };
            sync_claude_accounts(&store);
            usage::prewarm_agent_index(&home, PREWARM_DAYS);
            let index_ms = t0.elapsed().as_millis() as u64;
            for (k, days, prices, tz) in keys {
                if !cache().lock().inflight.insert(k.clone()) {
                    continue;
                }
                let _ = refresh(&store, &home, days, prices, tz, &k);
            }
            tracing::info!(
                index_ms,
                total_ms = t0.elapsed().as_millis() as u64,
                "usage_prewarm_done"
            );
        });
    if let Err(e) = spawned {
        tracing::warn!(error = %e, "usage_prewarm_spawn_failed");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(day: &str, id: &str, input: u64) -> String {
        format!(
            "{{\"type\":\"assistant\",\"timestamp\":\"{day}T00:00:00Z\",\"message\":{{\"id\":\"{id}\",\"model\":\"claude-haiku-4-5\",\"usage\":{{\"input_tokens\":{input},\"output_tokens\":1}}}}}}\n"
        )
    }

    #[test]
    fn window_starts_at_local_midnight() {
        // 2026-12-15T17:00Z : 9 h du matin en Californie (UTC-8).
        let now = usage::hour_key_ms("2026-12-15T17").unwrap();
        let utc = since_ms_at(now, 30, 0);
        assert_eq!(usage::hour_from_ms(utc), "2026-11-16T00");
        let pst = since_ms_at(now, 30, -480);
        assert_eq!(usage::hour_from_ms(pst), "2026-11-16T08");
        assert_eq!(usage::local_day_from_ms(pst, -480), "2026-11-16");
        // 2026-12-15T05:00Z est encore le 14 en Californie : la fenêtre finit le 14.
        let late = usage::hour_key_ms("2026-12-15T05").unwrap();
        assert_eq!(
            usage::local_day_from_ms(since_ms_at(late, 1 + 1, -480), -480),
            "2026-12-13"
        );
        assert_eq!(clamp_tz(Some(-5000)), -840);
        assert_eq!(clamp_tz(None), 0);
    }

    #[tokio::test]
    async fn serves_cached_report_then_refreshes_in_background() {
        let data = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let store = Arc::new(FondationStore::open(data.path()).unwrap());
        let pdir = home.path().join(".claude/projects/-p");
        std::fs::create_dir_all(&pdir).unwrap();
        let day = usage::day_from_ms(now_ms());
        std::fs::write(pdir.join("a.jsonl"), line(&day, "a", 10)).unwrap();

        // Sans cache et avec suivi : réponse immédiate « pending », calcul lancé.
        let first = agent_usage(Arc::clone(&store), home.path().into(), 7, 0, true)
            .await
            .unwrap();
        assert!(first.pending);
        assert!(first.progress.is_some());
        let mut rep = first;
        for _ in 0..200 {
            rep = agent_usage(Arc::clone(&store), home.path().into(), 7, 0, true)
                .await
                .unwrap();
            if !rep.pending {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert!(!rep.pending);
        assert_eq!(rep.totals.tokens.input_tokens, 10);
        assert!(rep.generated_at_ms.is_some());
        assert!(data.path().join(SUMMARY_FILE).exists());

        // Le rapport frais est resservi tel quel, même si les journaux changent.
        std::fs::write(pdir.join("b.jsonl"), line(&day, "b", 5)).unwrap();
        let again = agent_usage(Arc::clone(&store), home.path().into(), 7, 0, false)
            .await
            .unwrap();
        assert_eq!(again.totals.tokens.input_tokens, 10);
        assert!(!again.refreshing);

        // Rapport périmé : servi tout de suite, puis recalculé en arrière-plan.
        {
            let mut c = cache().lock();
            for e in c.entries.values_mut() {
                e.generated_ms -= FRESH_MS + 1;
            }
        }
        let stale = agent_usage(Arc::clone(&store), home.path().into(), 7, 0, false)
            .await
            .unwrap();
        assert_eq!(stale.totals.tokens.input_tokens, 10);
        assert!(stale.refreshing);
        let mut fresh = stale;
        for _ in 0..200 {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            fresh = agent_usage(Arc::clone(&store), home.path().into(), 7, 0, false)
                .await
                .unwrap();
            if fresh.totals.tokens.input_tokens == 15 {
                break;
            }
        }
        assert_eq!(fresh.totals.tokens.input_tokens, 15);

        // Rapports relus depuis le disque (redémarrage du daemon).
        let bytes = std::fs::read(data.path().join(SUMMARY_FILE)).unwrap();
        let stored: Stored = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(stored.entries.len(), 1);
        assert_eq!(stored.entries[0].days, 7);
    }
}
