//! Cache des listes forge (PR, issues) lues par `gh` : réponse immédiate, revalidation en fond.
//!
//! Une liste PR de six dépôts coûte 5 à 30 s chez GitHub. Les écrans iOS et Mac la redemandent
//! à chaque ouverture d'onglet, à chaque tirage et parfois en double (deux vues montées). Ce
//! module garde la dernière réponse de chaque requête :
//!
//! - **TTL court** : une entrée plus jeune que `ttl` est rendue telle quelle, sans `gh`.
//! - **Stale-while-revalidate** : une entrée plus vieille est rendue tout de suite (marquée
//!   `stale`) et une seule revalidation part en fond.
//! - **Coalescence** : deux appels concurrents sur la même clé attendent le même `gh`, jamais deux.
//! - **Persistance** : les entrées vivent aussi dans `<data_dir>/cache/forge-lists.json`, pour
//!   qu'un daemon relancé réponde dès le premier appel (en `stale`, puis revalidé).
//!
//! Les erreurs ne sont jamais mises en cache : la requête suivante réessaie.

use std::collections::HashMap;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Âge au-delà duquel une entrée persistée n'est plus montrée (trop vieille pour aider).
pub const MAX_STALE: Duration = Duration::from_secs(7 * 24 * 3600);
/// Plus d'entrées que ça : les plus vieilles partent (une clé par état, limite et liste).
const MAX_ENTRIES: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Entry {
    value: Value,
    /// Millisecondes Unix de la lecture `gh` qui l'a produite.
    fetched_at_ms: u64,
}

/// Comment une réponse a été servie (rendu au client dans `cache`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CacheStatus {
    /// Lue chez la forge pour cet appel (ou pour un appel concurrent qu'il a rejoint).
    Miss,
    /// Entrée plus jeune que le TTL.
    Fresh,
    /// Entrée plus vieille que le TTL, rendue pendant qu'une revalidation tourne.
    Stale,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CacheMeta {
    pub status: CacheStatus,
    pub fetched_at_ms: u64,
    pub age_ms: u64,
}

/// Règle d'un appel.
#[derive(Debug, Clone, Copy)]
pub struct Policy {
    pub ttl: Duration,
    /// Vrai : ne jamais rendre une entrée plus vieille que le TTL, attendre la lecture
    /// (rejoint celle qui tourne déjà). Tirage pour rafraîchir et deuxième passe du client.
    pub fresh: bool,
}

pub struct SwrCache {
    entries: Mutex<HashMap<String, Entry>>,
    locks: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    persist: Option<PathBuf>,
    now: Box<dyn Fn() -> u64 + Send + Sync>,
}

fn wall_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

impl SwrCache {
    pub fn in_memory() -> Self {
        Self::with_clock(None, Box::new(wall_ms))
    }

    /// Cache adossé à un fichier JSON (lu une fois, réécrit à chaque lecture forge réussie).
    pub fn persisted(path: PathBuf) -> Self {
        let cache = Self::with_clock(Some(path.clone()), Box::new(wall_ms));
        if let Ok(raw) = std::fs::read(&path)
            && let Ok(map) = serde_json::from_slice::<HashMap<String, Entry>>(&raw)
        {
            *cache.entries.lock() = map;
        }
        cache
    }

    pub fn with_clock(persist: Option<PathBuf>, now: Box<dyn Fn() -> u64 + Send + Sync>) -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
            locks: Mutex::new(HashMap::new()),
            persist,
            now,
        }
    }

    fn lock_for(&self, key: &str) -> Arc<tokio::sync::Mutex<()>> {
        Arc::clone(self.locks.lock().entry(key.to_string()).or_default())
    }

    fn peek(&self, key: &str) -> Option<Entry> {
        self.entries.lock().get(key).cloned()
    }

    fn meta(&self, e: &Entry, status: CacheStatus) -> CacheMeta {
        CacheMeta {
            status,
            fetched_at_ms: e.fetched_at_ms,
            age_ms: (self.now)().saturating_sub(e.fetched_at_ms),
        }
    }

    fn store(&self, key: &str, value: Value) -> Entry {
        let entry = Entry {
            value,
            fetched_at_ms: (self.now)(),
        };
        let snapshot = {
            let mut map = self.entries.lock();
            map.insert(key.to_string(), entry.clone());
            if map.len() > MAX_ENTRIES {
                let mut ages: Vec<(String, u64)> = map
                    .iter()
                    .map(|(k, e)| (k.clone(), e.fetched_at_ms))
                    .collect();
                ages.sort_by_key(|(_, at)| *at);
                for (k, _) in ages.into_iter().take(map.len() - MAX_ENTRIES) {
                    map.remove(&k);
                }
            }
            self.persist.as_ref().map(|_| map.clone())
        };
        if let (Some(path), Some(map)) = (&self.persist, snapshot) {
            write_atomic(path, &map);
        }
        entry
    }

    /// Entrée connue pour `key`, quel que soit son âge (au plus `MAX_STALE`).
    #[cfg(test)]
    pub fn cached(&self, key: &str) -> Option<(Value, CacheMeta)> {
        let e = self.peek(key)?;
        let age = (self.now)().saturating_sub(e.fetched_at_ms);
        (age <= MAX_STALE.as_millis() as u64).then(|| {
            let meta = self.meta(&e, CacheStatus::Stale);
            (e.value, meta)
        })
    }

    /// Lit `key` selon `policy`. `fetch` n'est appelé que si aucune entrée utilisable n'existe ;
    /// les appels concurrents sur la même clé partagent un seul `fetch`. `fetch` rend la valeur
    /// et dit si elle mérite d'être gardée (une liste où tous les projets ont échoué ne l'est pas).
    pub async fn get<F, Fut>(
        self: &Arc<Self>,
        key: &str,
        policy: Policy,
        fetch: F,
    ) -> Result<(Value, CacheMeta), String>
    where
        F: FnOnce() -> Fut + Send + 'static,
        Fut: Future<Output = Result<(Value, bool), String>> + Send + 'static,
    {
        let ttl_ms = policy.ttl.as_millis() as u64;
        let started = (self.now)();
        if let Some(e) = self.peek(key) {
            let age = started.saturating_sub(e.fetched_at_ms);
            if age < ttl_ms {
                let meta = self.meta(&e, CacheStatus::Fresh);
                return Ok((e.value, meta));
            }
            if !policy.fresh && age <= MAX_STALE.as_millis() as u64 {
                self.revalidate_in_background(key, fetch);
                let meta = self.meta(&e, CacheStatus::Stale);
                return Ok((e.value, meta));
            }
        }
        let lock = self.lock_for(key);
        let _guard = lock.lock().await;
        // Un appel concurrent a lu pendant l'attente : on rend son résultat (coalescence).
        if let Some(e) = self.peek(key)
            && e.fetched_at_ms >= started
        {
            let meta = self.meta(&e, CacheStatus::Miss);
            return Ok((e.value, meta));
        }
        let (value, keep) = fetch().await?;
        if !keep {
            let now = (self.now)();
            let meta = CacheMeta {
                status: CacheStatus::Miss,
                fetched_at_ms: now,
                age_ms: 0,
            };
            return Ok((value, meta));
        }
        let e = self.store(key, value);
        let meta = self.meta(&e, CacheStatus::Miss);
        Ok((e.value, meta))
    }

    /// Une seule revalidation par clé : si une lecture tourne déjà, rien ne part.
    fn revalidate_in_background<F, Fut>(self: &Arc<Self>, key: &str, fetch: F)
    where
        F: FnOnce() -> Fut + Send + 'static,
        Fut: Future<Output = Result<(Value, bool), String>> + Send + 'static,
    {
        let lock = self.lock_for(key);
        let Ok(guard) = lock.try_lock_owned() else {
            return;
        };
        let this = Arc::clone(self);
        let key = key.to_string();
        tokio::spawn(async move {
            let _guard = guard;
            if let Ok((value, true)) = fetch().await {
                this.store(&key, value);
            }
        });
    }

    /// Oublie les entrées dont la clé commence par `prefix` (après une écriture : fusion,
    /// fermeture, libellé), pour que la lecture suivante reparte de la forge.
    pub fn invalidate_prefix(&self, prefix: &str) {
        self.entries.lock().retain(|k, _| !k.starts_with(prefix));
    }
}

fn write_atomic(path: &Path, map: &HashMap<String, Entry>) {
    let Ok(raw) = serde_json::to_vec(map) else {
        return;
    };
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let tmp = path.with_extension("json.tmp");
    if std::fs::write(&tmp, raw).is_ok() {
        let _ = std::fs::rename(&tmp, path);
    }
}

/// Cache partagé des listes forge d'un dossier de données (un par daemon, isolé en test).
pub fn lists_for(data_dir: &Path) -> Arc<SwrCache> {
    static CACHES: OnceLock<Mutex<HashMap<PathBuf, Arc<SwrCache>>>> = OnceLock::new();
    let mut map = CACHES.get_or_init(Default::default).lock();
    Arc::clone(map.entry(data_dir.to_path_buf()).or_insert_with(|| {
        Arc::new(SwrCache::persisted(
            data_dir.join("cache").join("forge-lists.json"),
        ))
    }))
}

/// Lance `f` sur un fil bloquant avec une limite de temps ; le message d'erreur est lisible.
pub async fn blocking_with_timeout<T: Send + 'static>(
    limit: Duration,
    f: impl FnOnce() -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    match tokio::time::timeout(limit, tokio::task::spawn_blocking(f)).await {
        Ok(Ok(r)) => r,
        Ok(Err(e)) => Err(e.to_string()),
        Err(_) => Err(format!("GitHub didn't answer within {} s", limit.as_secs())),
    }
}

/// Vrai si le dépôt a au moins un remote : sans remote, `gh` ne peut rien lister et T3 n'affiche
/// rien pour ce projet (pas d'erreur « no git remotes found » par projet).
pub fn has_git_remote(root: &Path) -> bool {
    std::process::Command::new("git")
        .current_dir(root)
        .args(["remote"])
        .output()
        .map(|o| o.status.success() && !o.stdout.iter().all(u8::is_ascii_whitespace))
        .unwrap_or(true)
}

/// Erreur `gh` qui veut dire « ce projet n'a pas de dépôt distant lisible » : pas une panne.
pub fn is_no_remote_error(message: &str) -> bool {
    let m = message.to_ascii_lowercase();
    m.contains("no git remotes found")
        || m.contains(
            "none of the git remotes configured for this repository point to a known github host",
        )
        || m.contains("not a git repository")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

    fn clocked() -> (Arc<SwrCache>, Arc<AtomicU64>) {
        let t = Arc::new(AtomicU64::new(1_000_000));
        let c = Arc::clone(&t);
        (
            Arc::new(SwrCache::with_clock(
                None,
                Box::new(move || c.load(Ordering::SeqCst)),
            )),
            t,
        )
    }

    fn policy(ttl_s: u64, fresh: bool) -> Policy {
        Policy {
            ttl: Duration::from_secs(ttl_s),
            fresh,
        }
    }

    #[tokio::test]
    async fn fresh_entry_skips_fetch() {
        let (cache, _) = clocked();
        let calls = Arc::new(AtomicUsize::new(0));
        for _ in 0..3 {
            let c = Arc::clone(&calls);
            let (v, _) = cache
                .get("k", policy(30, false), move || async move {
                    c.fetch_add(1, Ordering::SeqCst);
                    Ok((Value::from(1), true))
                })
                .await
                .unwrap();
            assert_eq!(v, Value::from(1));
        }
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn concurrent_misses_coalesce_into_one_fetch() {
        let (cache, _) = clocked();
        let calls = Arc::new(AtomicUsize::new(0));
        let mut set = tokio::task::JoinSet::new();
        for _ in 0..8 {
            let cache = Arc::clone(&cache);
            let c = Arc::clone(&calls);
            set.spawn(async move {
                cache
                    .get("k", policy(30, true), move || async move {
                        c.fetch_add(1, Ordering::SeqCst);
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        Ok((Value::from("list"), true))
                    })
                    .await
                    .unwrap()
                    .0
            });
        }
        while let Some(v) = set.join_next().await {
            assert_eq!(v.unwrap(), Value::from("list"));
        }
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "one gh call for 8 requests"
        );
    }

    #[tokio::test]
    async fn stale_entry_is_served_then_revalidated_once() {
        let (cache, clock) = clocked();
        cache
            .get("k", policy(30, false), || async {
                Ok((Value::from("old"), true))
            })
            .await
            .unwrap();
        clock.fetch_add(60_000, Ordering::SeqCst);
        let calls = Arc::new(AtomicUsize::new(0));
        let (gate_tx, gate_rx) = tokio::sync::oneshot::channel::<()>();
        let c = Arc::clone(&calls);
        let (v, meta) = cache
            .get("k", policy(30, false), move || async move {
                c.fetch_add(1, Ordering::SeqCst);
                let _ = gate_rx.await;
                Ok((Value::from("new"), true))
            })
            .await
            .unwrap();
        assert_eq!(v, Value::from("old"));
        assert_eq!(meta.status, CacheStatus::Stale);
        assert_eq!(meta.age_ms, 60_000);
        // Une deuxième lecture périmée pendant la revalidation n'en lance pas une autre.
        let c2 = Arc::clone(&calls);
        let (v2, _) = cache
            .get("k", policy(30, false), move || async move {
                c2.fetch_add(1, Ordering::SeqCst);
                Ok((Value::from("other"), true))
            })
            .await
            .unwrap();
        assert_eq!(v2, Value::from("old"));
        // La deuxième passe du client (`fresh`) rejoint la revalidation en cours.
        let waiter = {
            let cache = Arc::clone(&cache);
            let c3 = Arc::clone(&calls);
            tokio::spawn(async move {
                cache
                    .get("k", policy(30, true), move || async move {
                        c3.fetch_add(1, Ordering::SeqCst);
                        Ok((Value::from("third"), true))
                    })
                    .await
                    .unwrap()
            })
        };
        tokio::time::sleep(Duration::from_millis(20)).await;
        gate_tx.send(()).unwrap();
        let (v3, meta3) = waiter.await.unwrap();
        assert_eq!(v3, Value::from("new"));
        assert_eq!(meta3.status, CacheStatus::Miss);
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn errors_are_not_cached() {
        let (cache, _) = clocked();
        let r = cache
            .get("k", policy(30, false), || async {
                Err::<(Value, bool), _>("boom".to_string())
            })
            .await;
        assert_eq!(r.unwrap_err(), "boom");
        let (v, meta) = cache
            .get("k", policy(30, false), || async {
                Ok((Value::from(2), true))
            })
            .await
            .unwrap();
        assert_eq!(v, Value::from(2));
        assert_eq!(meta.status, CacheStatus::Miss);
    }

    #[tokio::test]
    async fn persisted_entries_survive_a_restart_as_stale() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("cache/forge-lists.json");
        {
            let cache = Arc::new(SwrCache::persisted(path.clone()));
            cache
                .get("prs|open|30", policy(30, false), || async {
                    Ok((serde_json::json!({"items": [1, 2]}), true))
                })
                .await
                .unwrap();
        }
        let reborn = SwrCache::persisted(path);
        let (v, meta) = reborn.cached("prs|open|30").expect("entry kept on disk");
        assert_eq!(v["items"][1], 2);
        assert_eq!(meta.status, CacheStatus::Stale);
    }

    #[tokio::test]
    async fn invalidate_prefix_forces_next_fetch() {
        let (cache, _) = clocked();
        cache
            .get("prs|open|30", policy(30, false), || async {
                Ok((Value::from(1), true))
            })
            .await
            .unwrap();
        cache.invalidate_prefix("prs|");
        let (v, meta) = cache
            .get("prs|open|30", policy(30, false), || async {
                Ok((Value::from(2), true))
            })
            .await
            .unwrap();
        assert_eq!((v, meta.status), (Value::from(2), CacheStatus::Miss));
    }

    #[test]
    fn no_remote_errors_are_recognised() {
        assert!(is_no_remote_error("forge CLI error: no git remotes found"));
        assert!(is_no_remote_error("no git remotes found"));
        assert!(!is_no_remote_error("HTTP 502: Bad Gateway"));
    }

    #[test]
    fn repo_without_remote_is_detected() {
        let dir = tempfile::tempdir().unwrap();
        let ok = std::process::Command::new("git")
            .current_dir(dir.path())
            .args(["init", "-q"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if !ok {
            return;
        }
        assert!(!has_git_remote(dir.path()));
        std::process::Command::new("git")
            .current_dir(dir.path())
            .args(["remote", "add", "origin", "https://github.com/acme/x.git"])
            .status()
            .unwrap();
        assert!(has_git_remote(dir.path()));
    }
}
