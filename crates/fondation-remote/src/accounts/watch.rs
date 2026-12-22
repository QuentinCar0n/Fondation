//! Link health check at start and the MCP copy poll loop.
//!
//! At start every managed account gets its links repaired (a real file found where a link
//! should be is kept and reported). Then every 10 s the main MCP config is checked: when its
//! modification time changed (or an account copy is missing), the accounts that share MCP
//! servers without the linked settings file get their copy written again. The workspace has no
//! file-watch crate, so this polls.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use fondation_protocol::SharedItem;

use super::api::{paths, write_mcp_copy};
use super::paths::AccountPaths;
use super::sharing::{self, Problem};
use crate::FondationRuntime;

/// Repairs the links of every managed account. Returns `(account id, problem)`.
pub fn run_health_checks(rt: &FondationRuntime, paths: &AccountPaths) -> Vec<(String, Problem)> {
    let mut out = Vec::new();
    for row in rt.store.list_accounts().unwrap_or_default() {
        let dir = PathBuf::from(&row.config_dir);
        if !paths.is_managed_dir(&dir) || !dir.is_dir() {
            continue;
        }
        let main = paths.main_dir(&row.provider);
        match sharing::health_check(&main, &dir, &row.provider, &row.shared) {
            Ok(problems) => {
                for p in problems {
                    if p.issue == "relinked" {
                        tracing::info!(account_id = %row.id, item = ?p.item, "account_link_repaired");
                    } else {
                        tracing::warn!(account_id = %row.id, item = ?p.item, "account_real_file_kept");
                    }
                    out.push((row.id.clone(), p));
                }
            }
            Err(e) => tracing::warn!(account_id = %row.id, error = %e, "account_check_failed"),
        }
    }
    out
}

/// The main file an account's MCP copy follows, or `None` when it has no copy.
fn mcp_source(paths: &AccountPaths, provider: &str, shared: &[SharedItem]) -> Option<PathBuf> {
    if !shared.contains(&SharedItem::Mcp) {
        return None;
    }
    match provider {
        "codex" if shared.contains(&SharedItem::Settings) => None,
        "codex" => Some(paths.main_dir("codex").join("config.toml")),
        "claude" => Some(paths.main_claude_json()),
        p => Some(paths.main_dir(p).join(".claude.json")),
    }
}

fn mcp_copy_name(provider: &str) -> &'static str {
    if provider == "codex" {
        "config.toml"
    } else {
        ".claude.json"
    }
}

/// Writes the MCP copy of each account whose main file changed since `seen` (or whose copy is
/// missing). Returns how many copies were written.
pub fn sync_mcp_once(
    rt: &FondationRuntime,
    paths: &AccountPaths,
    seen: &mut HashMap<PathBuf, SystemTime>,
) -> usize {
    let rows = rt.store.list_accounts().unwrap_or_default();
    let mut changed: HashMap<PathBuf, bool> = HashMap::new();
    let mut written = 0;
    for row in rows {
        let Some(source) = mcp_source(paths, &row.provider, &row.shared) else {
            continue;
        };
        let dir = PathBuf::from(&row.config_dir);
        if !paths.is_managed_dir(&dir) || !dir.is_dir() {
            continue;
        }
        let source_changed = *changed.entry(source.clone()).or_insert_with(|| {
            let mtime = std::fs::metadata(&source).and_then(|m| m.modified()).ok();
            match mtime {
                Some(t) => seen.insert(source.clone(), t) != Some(t),
                None => seen.remove(&source).is_some(),
            }
        });
        let missing = !dir.join(mcp_copy_name(&row.provider)).exists();
        if !source_changed && !missing {
            continue;
        }
        match write_mcp_copy(paths, &row.provider, &dir, &row.shared) {
            Ok(true) => {
                written += 1;
                tracing::info!(account_id = %row.id, "account_mcp_copied");
            }
            Ok(false) => {}
            Err(e) => tracing::warn!(account_id = %row.id, error = %e, "account_mcp_copy_failed"),
        }
    }
    written
}

/// Health check once at start, then the MCP poll loop.
pub fn spawn(rt: Arc<FondationRuntime>) {
    tokio::spawn(async move {
        let p = paths(&rt);
        let check_rt = Arc::clone(&rt);
        let check_paths = p.clone();
        let _ =
            tokio::task::spawn_blocking(move || run_health_checks(&check_rt, &check_paths)).await;
        let mut seen = HashMap::new();
        let mut every = tokio::time::interval(Duration::from_secs(10));
        loop {
            every.tick().await;
            sync_mcp_once(&rt, &p, &mut seen);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_providers::ProviderRegistry;
    use fondation_store::{AccountRow, FondationStore};
    use std::path::Path;

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("data")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    /// A replay account (Claude layout, main at `<data>/replay-main`).
    fn setup(dir: &Path) -> (Arc<FondationRuntime>, AccountPaths, PathBuf) {
        let rt = runtime(dir);
        let paths = AccountPaths {
            data_dir: rt.store.data_dir().to_path_buf(),
            home: dir.join("home"),
            codex_home: None,
        };
        let acct = paths.account_dir("acc_1");
        std::fs::create_dir_all(&acct).unwrap();
        let main = paths.main_dir("replay");
        for item in SharedItem::ALL {
            sharing::link_item(&main, &acct, "replay", item).unwrap();
        }
        rt.store
            .upsert_account(&AccountRow {
                id: "acc_1".into(),
                provider: "replay".into(),
                label: "B".into(),
                color: None,
                config_dir: acct.display().to_string(),
                shared: SharedItem::ALL.to_vec(),
                instance_id: "acc_1".into(),
                created_at_ms: 1,
                last_used_at_ms: None,
            })
            .unwrap();
        (rt, paths, acct)
    }

    #[test]
    fn start_check_relinks_a_deleted_link() {
        let dir = tempfile::tempdir().unwrap();
        let (rt, paths, acct) = setup(dir.path());
        // A folder link: a junction or directory symlink on Windows, which `remove_file` refuses.
        fondation_platform::fs_link::remove_link(&acct.join("projects")).unwrap();
        let problems = run_health_checks(&rt, &paths);
        assert!(
            std::fs::symlink_metadata(acct.join("projects"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        // A missing link is made again silently: only a wrong link is "relinked".
        assert!(problems.iter().all(|(_, p)| p.issue != "real_file_kept"));
    }

    #[test]
    fn mcp_copy_follows_main_changes_only() {
        let dir = tempfile::tempdir().unwrap();
        let (rt, paths, acct) = setup(dir.path());
        let main_json = paths.main_dir("replay").join(".claude.json");
        std::fs::write(&main_json, r#"{"mcpServers":{"a":{}}}"#).unwrap();
        let mut seen = HashMap::new();
        assert_eq!(sync_mcp_once(&rt, &paths, &mut seen), 1);
        assert_eq!(sync_mcp_once(&rt, &paths, &mut seen), 0);
        std::fs::write(&main_json, r#"{"mcpServers":{"a":{},"b":{}}}"#).unwrap();
        let later = SystemTime::now() + Duration::from_secs(5);
        std::fs::File::options()
            .write(true)
            .open(&main_json)
            .unwrap()
            .set_modified(later)
            .unwrap();
        assert_eq!(sync_mcp_once(&rt, &paths, &mut seen), 1);
        let copy: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(acct.join(".claude.json")).unwrap())
                .unwrap();
        assert!(copy["mcpServers"]["b"].is_object());
    }
}
