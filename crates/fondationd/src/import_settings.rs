//! `fondationd import-settings`: imports the settings of another desktop agent app into this
//! data directory.
//!
//! Works on the store directly: run it while the daemon is stopped, or use the
//! `/api/import/settings` endpoint (Mac Settings > Import settings from another app) on a running one.
//! `--mac-defaults` also writes the Mac preferences (`defaults`), after an export of the domain.

use std::path::{Path, PathBuf};
use std::process::Command;

use fondation_remote::settings_import::{
    self, BACKUP_KEY, Entry, MAC_DOMAIN, Plan, Status, Target,
};
use fondation_store::FondationStore;
use serde_json::{Value, json};

pub struct Args {
    pub dry_run: bool,
    pub undo: bool,
    pub source_dir: Option<PathBuf>,
    pub mac_defaults: bool,
    pub json: bool,
}

pub(crate) fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn short(v: &Value) -> String {
    let s = match v {
        Value::Null => "-".to_string(),
        Value::String(s) => format!("{s:?}"),
        other => other.to_string(),
    };
    if s.chars().count() > 48 {
        format!("{}…", s.chars().take(47).collect::<String>())
    } else {
        s
    }
}

fn status_label(s: Status) -> &'static str {
    match s {
        Status::Apply => "apply",
        Status::Unchanged => "unchanged",
        Status::Client => "client",
        Status::Delegated => "delegated",
        Status::Skipped => "skipped",
        Status::UiState => "ui-state",
        Status::NoEquivalent => "no-equivalent",
    }
}

/// Current value of a Mac preference, as `defaults read` prints it.
fn mac_read(key: &str) -> Option<String> {
    let out = Command::new("/usr/bin/defaults")
        .args(["read", MAC_DOMAIN, key])
        .output()
        .ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// The same value printed the way `defaults read` would.
fn mac_repr(v: &Value) -> Option<String> {
    Some(match v {
        Value::Bool(b) => if *b { "1" } else { "0" }.into(),
        Value::Number(n) => n.to_string(),
        Value::String(s) => s.clone(),
        _ => return None,
    })
}

fn mac_write(key: &str, v: &Value) -> bool {
    let (flag, val) = match v {
        Value::Bool(b) => (
            "-bool",
            if *b {
                "true".to_string()
            } else {
                "false".to_string()
            },
        ),
        Value::Number(n) if n.is_i64() => ("-int", n.to_string()),
        Value::Number(n) => ("-float", n.to_string()),
        Value::String(s) => ("-string", s.clone()),
        _ => return false,
    };
    Command::new("/usr/bin/defaults")
        .args(["write", MAC_DOMAIN, key, flag, &val])
        .status()
        .is_ok_and(|s| s.success())
}

fn print_plan(plan: &Plan) {
    println!("Source settings: {}", plan.source_dir);
    println!(
        "{:<14} {:<44} {:<28} {:<40} VALUE",
        "STATUS", "SOURCE KEY", "SOURCE VALUE", "FONDATION KEY"
    );
    for e in &plan.entries {
        println!(
            "{:<14} {:<44} {:<28} {:<40} {}",
            status_label(e.status),
            e.source_key,
            short(&e.source_value),
            if e.key.is_empty() {
                "-".to_string()
            } else {
                format!("{}:{}", target_label(e.target), e.key)
            },
            short(&e.value),
        );
    }
    println!(
        "\napply {}  unchanged {}  client {}  delegated {}  skipped {}  ui-state {}  no-equivalent {}",
        plan.count(Status::Apply),
        plan.count(Status::Unchanged),
        plan.count(Status::Client),
        plan.count(Status::Delegated),
        plan.count(Status::Skipped),
        plan.count(Status::UiState),
        plan.count(Status::NoEquivalent),
    );
}

fn target_label(t: Target) -> &'static str {
    match t {
        Target::Kv => "kv",
        Target::MacPref => "mac",
        Target::IosPref => "ios",
        Target::Provider => "provider",
        Target::Project => "project",
        Target::None => "-",
    }
}

fn mac_entries(plan: &Plan) -> Vec<&Entry> {
    plan.entries
        .iter()
        .filter(|e| e.target == Target::MacPref && e.status == Status::Client)
        .collect()
}

pub fn run(data_dir: &Path, args: Args) -> i32 {
    let store = match FondationStore::open(data_dir) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("cannot open {}: {e}", data_dir.display());
            return 1;
        }
    };
    let now = now_ms();
    if args.undo {
        let mac_export = store.get_kv(BACKUP_KEY).ok().flatten().and_then(|b| {
            b.get("mac_export")
                .and_then(Value::as_str)
                .map(String::from)
        });
        match settings_import::undo(&store, now) {
            Ok(r) => println!("Restored {} daemon values.", r.len()),
            Err(e) => {
                eprintln!("undo failed: {e}");
                return 1;
            }
        }
        if args.mac_defaults {
            match mac_export {
                Some(f) => {
                    let ok = Command::new("/usr/bin/defaults")
                        .args(["import", MAC_DOMAIN, &f])
                        .status()
                        .is_ok_and(|s| s.success());
                    println!(
                        "Mac preferences {} from {f}",
                        if ok { "restored" } else { "NOT restored" }
                    );
                }
                None => println!("No Mac preferences export to restore."),
            }
        }
        return 0;
    }
    let source_dir = args
        .source_dir
        .unwrap_or_else(settings_import::default_source_dir);
    let mut plan = settings_import::build_plan(&store, &source_dir, now);
    // Mac preferences: compare with the current values.
    let mut mac_todo: Vec<(String, Value)> = Vec::new();
    if args.mac_defaults {
        for e in plan
            .entries
            .iter_mut()
            .filter(|e| e.target == Target::MacPref && e.status == Status::Client)
        {
            let cur = mac_read(&e.key);
            e.current = cur.clone().map(Value::String);
            if cur != mac_repr(&e.value) {
                mac_todo.push((e.key.clone(), e.value.clone()));
            }
        }
    }
    if args.dry_run {
        if args.json {
            println!(
                "{}",
                serde_json::to_string_pretty(&plan).unwrap_or_default()
            );
        } else {
            print_plan(&plan);
            if args.mac_defaults {
                println!(
                    "Mac preferences to write: {} of {}",
                    mac_todo.len(),
                    mac_entries(&plan).len()
                );
            }
        }
        return 0;
    }
    let plan = match settings_import::apply(&store, plan, now) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("import failed: {e}");
            return 1;
        }
    };
    if args.mac_defaults && !mac_todo.is_empty() {
        let dir = data_dir.join("backups");
        let _ = std::fs::create_dir_all(&dir);
        let export = dir.join(format!("mac-prefs-{now}.plist"));
        let exported = Command::new("/usr/bin/defaults")
            .args(["export", MAC_DOMAIN, &export.display().to_string()])
            .status()
            .is_ok_and(|s| s.success());
        if !exported {
            eprintln!("cannot export {MAC_DOMAIN}: Mac preferences left unchanged");
            return 1;
        }
        // The first export is the one to restore.
        let mut backup = store
            .get_kv(BACKUP_KEY)
            .ok()
            .flatten()
            .unwrap_or_else(|| json!({"kv": {}, "providers": {}}));
        if backup.get("mac_export").is_none() {
            backup["mac_export"] = json!(export.display().to_string());
            let _ = store.put_kv(BACKUP_KEY, &backup, now);
        }
        let mut written = 0;
        for (k, v) in &mac_todo {
            if mac_write(k, v) {
                written += 1;
            } else {
                eprintln!("defaults write failed: {k}");
            }
        }
        // The app will not apply these preferences a second time.
        if let Some(id) = store
            .get_kv(settings_import::CLIENT_PREFS_KEY)
            .ok()
            .flatten()
            .and_then(|c| c["import_id"].as_str().map(String::from))
        {
            mac_write("fondation.settingsImport.appliedId", &json!(id));
        }
        println!(
            "Mac preferences written: {written} (backup {})",
            export.display()
        );
    }
    if args.json {
        println!(
            "{}",
            serde_json::to_string_pretty(&plan).unwrap_or_default()
        );
    } else {
        print_plan(&plan);
        println!("Daemon values written: {}", plan.applied);
        if let Some(f) = &plan.backup_file {
            println!("Backup: {f}");
        }
    }
    0
}
