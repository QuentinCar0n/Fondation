//! `fondationd update`: self-update of a standalone install (CLI, Linux, `install.sh`) from the
//! signed manifest of the latest GitHub Release. Inside the macOS app bundle the app updates
//! this binary with Sparkle, and Homebrew installs are updated by `brew upgrade`.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_remote::self_update::CURRENT_VERSION;
use fondation_update::{Channel, fetch};

pub struct UpdateArgs {
    pub check: bool,
    pub channel: String,
    pub rollback: bool,
    pub manifest_url: Option<String>,
    /// Data directory whose database a rollback puts back at the previous binary's schema.
    pub data_dir: PathBuf,
}

/// Runs the command and returns the process exit code.
pub async fn run(args: UpdateArgs) -> i32 {
    match run_inner(args).await {
        Ok(code) => code,
        Err(e) => {
            eprintln!("error: {e}");
            1
        }
    }
}

fn resolved_exe() -> Result<PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| format!("Cannot locate this binary: {e}"))?;
    // Follow symlinks (~/.local/bin/fondationd, package managers) to the real file.
    Ok(std::fs::canonicalize(&exe).unwrap_or(exe))
}

async fn run_inner(args: UpdateArgs) -> Result<i32, String> {
    let exe = resolved_exe()?;
    if args.rollback {
        run_rollback(&exe, &args.data_dir)?;
        println!("Restored the previous fondationd at {}.", shown(&exe));
        return Ok(0);
    }
    let embedded = fondation_update::is_embedded_in_app(&exe);
    let homebrew = exe.to_string_lossy().contains("/Cellar/");
    if embedded && !args.check {
        println!(
            "This fondationd is part of the Fondation app, which updates it. Use Fondation > Check for Updates."
        );
        return Ok(3);
    }
    if homebrew && !args.check {
        println!("This fondationd was installed with Homebrew. Run: brew upgrade fondation");
        return Ok(3);
    }
    let channel: Channel = args.channel.parse()?;
    let key = fondation_update::EMBEDDED_PUBKEY.ok_or(
        "No update signing key is built into this fondationd, so updates cannot be verified.",
    )?;
    let token = fetch::token_from_env();
    let override_url = args
        .manifest_url
        .or_else(fondation_remote::self_update::manifest_url);
    let source =
        fondation_update::resolve_source(channel, override_url.as_deref(), token.as_deref())
            .await?;
    let manifest =
        fondation_update::fetch_verified_manifest(&source, key, token.as_deref()).await?;
    let target = fondation_update::platform_target();
    let result = fondation_update::evaluate(&manifest, CURRENT_VERSION, &target);
    println!("Installed : {CURRENT_VERSION} ({target})");
    println!("Channel   : {channel}");
    println!("Latest    : {} (manifest signature OK)", manifest.version);
    let Some(next) = result.target_version else {
        if fondation_update::compare_versions(&manifest.version, CURRENT_VERSION).is_lt() {
            println!("The published version is older than this one; downgrades are refused.");
        } else if !manifest.artifacts.iter().any(|a| a.target == target) {
            println!("No build is published for {target}.");
        } else {
            println!("fondationd is up to date.");
        }
        return Ok(0);
    };
    if args.check {
        println!(
            "Update available: {CURRENT_VERSION} to {next}{}",
            if result.required { " (required)" } else { "" }
        );
        if embedded {
            println!("The Fondation app installs it with Check for Updates.");
        } else if homebrew {
            println!("Run: brew upgrade fondation");
        } else {
            println!("Run: fondationd update");
        }
        return Ok(0);
    }
    fondation_update::ensure_upgrade(CURRENT_VERSION, &next)?;
    let artifact = manifest
        .artifacts
        .iter()
        .find(|a| a.target == target)
        .ok_or_else(|| format!("No build is published for {target}."))?;
    let url = source.artifact_url(&artifact.url);
    println!("Downloading {url}");
    let bytes = fondation_update::fetch_bytes(
        &url,
        token.as_deref(),
        source.api_download,
        Duration::from_secs(600),
    )
    .await?;
    fondation_update::verify_artifact(&bytes, &manifest.version, artifact, key)?;
    println!("Checksum and signature OK ({} bytes)", bytes.len());
    let version = manifest.version.clone();
    let rollback_point = {
        // One update at a time in this folder (Windows), to the schema record.
        let _lock = fondation_update::lock_updates(&exe)?;
        let state = fondation_update::install_release(
            &exe,
            &bytes,
            fondation_store::migrations::SCHEMA_VERSION,
            CURRENT_VERSION,
            &|p| fondation_update::version_health_check(p, &version),
        )?;
        // Windows records the schema with the new `.previous` (install_release).
        #[cfg(not(windows))]
        record_previous_schema(&exe);
        state
    };
    println!("Updated {} from {CURRENT_VERSION} to {next}.", shown(&exe));
    println!("{}", rollback_line(&rollback_point, &exe));
    #[cfg(not(windows))]
    println!("Restart running daemons to use it, for example: fondationd service install");
    #[cfg(windows)]
    println!(
        "A running fondationd keeps the previous version until it restarts: restart it from the Fondation app, or run schtasks /End /TN \"{task}\" then schtasks /Run /TN \"{task}\" (signing out and back in works too).",
        task = fondation_platform::service::TASK_NAME
    );
    Ok(0)
}

/// The one sentence about `fondationd update --rollback` after an update: the copy kept when
/// the rollback point is complete (always on macOS and Linux), else what is true instead.
fn rollback_line(state: &fondation_update::RollbackPoint, exe: &Path) -> String {
    match state.warning() {
        None => format!(
            "The previous binary is kept as {} (fondationd update --rollback).",
            shown(&fondation_update::backup_path(exe))
        ),
        Some(text) => text,
    }
}

/// A path as printed: on Windows without the `\\?\` prefix `canonicalize` adds.
fn shown(path: &Path) -> String {
    fondation_update::shown(path)
}

/// `fondationd update --rollback`: under the folder's update lock, a previous binary must be
/// kept (and on Windows both programs must be movable) before anything changes; then the
/// database goes back, then the programs.
///
/// The database goes back first on purpose: a stop in the middle then leaves a binary that can
/// open it (the current one migrates it again), and the same command, run again, finishes the
/// rollback. When the programs cannot be swapped after the database went back, the message says
/// so, with where the migrated database is.
fn run_rollback(exe: &Path, data_dir: &Path) -> Result<(), String> {
    let _lock = fondation_update::lock_updates(exe)?;
    fondation_update::rollback_check(exe)?;
    let restored = restore_database_for_rollback(exe, data_dir)?;
    match fondation_update::rollback(exe) {
        Ok(note) => {
            if let Some(note) = note {
                println!("{note}");
            }
            Ok(())
        }
        Err(e) => Err(match restored {
            Some((schema, aside)) => format!(
                "The database is back at schema {schema} (the migrated one is kept at {}), but the previous programs could not be put in place. {e} Run `fondationd update --rollback` again to finish the rollback.",
                shown(&aside)
            ),
            None => e,
        }),
    }
}

/// Records the schema this binary writes next to the copy kept as `<exe>.previous` (REL2).
#[cfg(not(windows))]
pub fn record_previous_schema(exe: &Path) {
    let schema = fondation_store::migrations::SCHEMA_VERSION;
    if let Err(e) = fondation_update::record_previous_schema(exe, schema) {
        eprintln!("warning: could not record the previous binary's database schema: {e}");
    }
}

/// REL2: before the binary goes back, the database goes back to the schema that binary reads,
/// from the copy taken before the migration. Done first: if it fails, nothing changed and the
/// current binary still opens the database. Needs the daemon stopped. The schema restored and
/// where the migrated database went, when it went back.
fn restore_database_for_rollback(
    exe: &Path,
    data_dir: &Path,
) -> Result<Option<(u32, PathBuf)>, String> {
    use fondation_store::migrations::backup;
    let Some(schema) = fondation_update::previous_schema(exe) else {
        println!(
            "The previous fondationd was kept by an older update that did not record its database schema; the database is left as is."
        );
        return Ok(None);
    };
    let Some(copy) = backup::rollback_plan(data_dir, schema)? else {
        return Ok(None);
    };
    let _lock = crate::data_dir_lock::DataDirLock::acquire(data_dir).map_err(|e| match e {
        #[cfg(not(windows))]
        crate::data_dir_lock::LockError::Held => format!(
            "A fondationd is running on {}. Stop it first (fondationd service uninstall, or quit the app), then run the rollback again.",
            data_dir.display()
        ),
        #[cfg(windows)]
        crate::data_dir_lock::LockError::Held => format!(
            "A fondationd is running on {}. Stop it first (schtasks /End /TN \"{}\", or fondationd service uninstall), then run the rollback again.",
            shown(data_dir),
            fondation_platform::service::TASK_NAME
        ),
        crate::data_dir_lock::LockError::Io(e) => {
            format!("Could not lock {}: {e}", data_dir.display())
        }
    })?;
    let aside = backup::restore(data_dir, &copy)?;
    println!(
        "Restored the database at schema {schema} from {}. The migrated database is kept at {}.",
        shown(&copy),
        shown(&aside)
    );
    Ok(Some((schema, aside)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_store::migrations::{SCHEMA_VERSION, backup};

    /// A data directory migrated from schema 0 by the current store, with its pre-migration
    /// copy.
    fn migrated_data_dir(dir: &Path) {
        let conn = rusqlite::Connection::open(dir.join("state.sqlite")).unwrap();
        conn.execute_batch(
            "CREATE TABLE kv_settings (key TEXT PRIMARY KEY, json TEXT NOT NULL,
                 updated_at INTEGER NOT NULL);",
        )
        .unwrap();
        drop(conn);
        drop(fondation_store::FondationStore::open(dir).unwrap());
        assert!(backup::backup_path(dir, 0).exists());
    }

    /// Item 3: without a previous binary the rollback stops before the database goes back.
    #[test]
    fn a_rollback_without_a_previous_binary_leaves_the_database() {
        let data = tempfile::tempdir().unwrap();
        let bin = tempfile::tempdir().unwrap();
        migrated_data_dir(data.path());
        let exe = bin
            .path()
            .join(format!("fondationd{}", std::env::consts::EXE_SUFFIX));
        std::fs::write(&exe, b"new").unwrap();
        // A schema left by an update whose `.previous` is gone.
        fondation_update::record_previous_schema(&exe, 0).unwrap();
        let err = run_rollback(&exe, data.path()).unwrap_err();
        assert_eq!(err, "No previous version is kept next to this binary.");
        assert_eq!(
            backup::current_version(data.path()).unwrap(),
            Some(SCHEMA_VERSION)
        );
    }

    /// Item 3: the programs cannot be swapped after the database went back: the message says
    /// where the database is and that the same command finishes the rollback, which it does.
    #[cfg(windows)]
    #[test]
    fn a_rollback_that_cannot_swap_says_how_to_finish() {
        let data = tempfile::tempdir().unwrap();
        let bin = tempfile::tempdir().unwrap();
        migrated_data_dir(data.path());
        let exe = bin.path().join("fondationd.exe");
        std::fs::write(&exe, b"new").unwrap();
        std::fs::write(fondation_update::backup_path(&exe), b"old").unwrap();
        fondation_update::record_previous_schema(&exe, 0).unwrap();
        // The check passes, but the swap finds no free old name: a folder with a file inside
        // takes each of them.
        for n in 0..1000 {
            let name = fondation_platform::exe_swap::old_name("fondationd.exe", n);
            std::fs::create_dir(bin.path().join(&name)).unwrap();
            std::fs::write(bin.path().join(&name).join("x"), b"").unwrap();
        }
        let err = run_rollback(&exe, data.path()).unwrap_err();
        assert!(err.contains("The database is back at schema 0"), "{err}");
        assert!(
            err.contains("Run `fondationd update --rollback` again"),
            "{err}"
        );
        assert!(err.contains("the programs were left as they were"), "{err}");
        assert_eq!(backup::current_version(data.path()).unwrap(), Some(0));
        assert_eq!(std::fs::read(&exe).unwrap(), b"new");
        // Free the names: the same command finishes, the database is left where it is.
        for n in 0..1000 {
            let name = fondation_platform::exe_swap::old_name("fondationd.exe", n);
            std::fs::remove_dir_all(bin.path().join(name)).unwrap();
        }
        run_rollback(&exe, data.path()).unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"old");
        assert_eq!(backup::current_version(data.path()).unwrap(), Some(0));
    }

    /// Round 3, item 2: one true sentence for each state of the rollback point.
    #[test]
    fn the_rollback_line_tells_the_state_of_the_rollback_point() {
        use fondation_update::RollbackPoint;
        let exe = Path::new("bin").join("fondationd");
        let complete = rollback_line(&RollbackPoint::Complete, &exe);
        assert!(
            complete.starts_with("The previous binary is kept as "),
            "{complete}"
        );
        assert!(
            complete.ends_with(" (fondationd update --rollback)."),
            "{complete}"
        );
        let older = rollback_line(
            &RollbackPoint::Older {
                why: "disk full".into(),
                version: Some("0.1.9".into()),
                left: Vec::new(),
            },
            &exe,
        );
        assert!(!older.contains("The previous binary is kept"), "{older}");
        assert!(
            older.contains("goes back to the version kept by the update before (0.1.9)"),
            "{older}"
        );
        let unknown = rollback_line(
            &RollbackPoint::Older {
                why: "disk full".into(),
                version: None,
                left: Vec::new(),
            },
            &exe,
        );
        assert!(
            unknown.contains("the version kept by the update before."),
            "{unknown}"
        );
        let none = rollback_line(
            &RollbackPoint::None {
                why: "disk full".into(),
                left: Vec::new(),
            },
            &exe,
        );
        assert!(!none.contains("The previous binary is kept"), "{none}");
        assert!(
            none.contains("no rollback is possible for this update"),
            "{none}"
        );
    }

    #[test]
    fn a_rollback_puts_the_database_back_at_the_previous_schema() {
        let data = tempfile::tempdir().unwrap();
        let bin = tempfile::tempdir().unwrap();
        migrated_data_dir(data.path());
        let exe = bin.path().join("fondationd");
        std::fs::write(&exe, b"new").unwrap();
        std::fs::write(fondation_update::backup_path(&exe), b"old").unwrap();

        // No recorded schema: the database is left alone.
        restore_database_for_rollback(&exe, data.path()).unwrap();
        assert_eq!(
            backup::current_version(data.path()).unwrap(),
            Some(SCHEMA_VERSION)
        );

        fondation_update::record_previous_schema(&exe, 0).unwrap();
        // A running daemon holds the data directory: nothing is touched.
        {
            let _daemon = crate::data_dir_lock::DataDirLock::acquire(data.path()).unwrap();
            let err = restore_database_for_rollback(&exe, data.path()).unwrap_err();
            assert!(err.contains("Stop it first"), "{err}");
            assert_eq!(
                backup::current_version(data.path()).unwrap(),
                Some(SCHEMA_VERSION)
            );
        }
        restore_database_for_rollback(&exe, data.path()).unwrap();
        assert_eq!(backup::current_version(data.path()).unwrap(), Some(0));
    }
}
