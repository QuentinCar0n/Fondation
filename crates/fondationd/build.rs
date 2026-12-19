//! Records the commit a binary was built from, shown by `fondationd --version`.
//! `FONDATION_GIT_COMMIT` (CI) wins, otherwise `git rev-parse`, otherwise "unknown".
//! `FONDATION_BUILD_VERSION` overrides the crate version (local release rehearsals).

use std::process::Command;

fn main() {
    println!("cargo:rerun-if-env-changed=FONDATION_GIT_COMMIT");
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let head = root.join(".git/HEAD");
    if head.exists() {
        println!("cargo:rerun-if-changed={}", head.display());
        if let Some(r) = std::fs::read_to_string(&head)
            .ok()
            .and_then(|h| h.strip_prefix("ref: ").map(|r| r.trim().to_string()))
        {
            let branch = root.join(".git").join(r);
            if branch.exists() {
                println!("cargo:rerun-if-changed={}", branch.display());
            }
        }
    }
    let commit = std::env::var("FONDATION_GIT_COMMIT")
        .ok()
        .filter(|c| !c.trim().is_empty())
        .map(|c| c.trim().chars().take(12).collect::<String>())
        .or_else(|| {
            let out = Command::new("git")
                .args(["rev-parse", "--short=12", "HEAD"])
                .current_dir(&root)
                .output()
                .ok()?;
            out.status
                .success()
                .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
        })
        .filter(|c| !c.is_empty())
        .unwrap_or_else(|| "unknown".into());
    println!("cargo:rustc-env=FONDATION_GIT_COMMIT={commit}");
    println!("cargo:rerun-if-env-changed=FONDATION_BUILD_VERSION");
    let version = std::env::var("FONDATION_BUILD_VERSION")
        .ok()
        .filter(|v| !v.trim().is_empty())
        .unwrap_or_else(|| std::env::var("CARGO_PKG_VERSION").unwrap_or_default());
    println!("cargo:rustc-env=FONDATION_VERSION_LINE={version} ({commit})");
}
