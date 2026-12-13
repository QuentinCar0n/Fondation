//! `fondationd update`: self-update of a standalone install (CLI, Linux, `install.sh`) from the
//! signed manifest of the latest GitHub Release. Inside the macOS app bundle the app updates
//! this binary with Sparkle, and Homebrew installs are updated by `brew upgrade`.

use std::path::PathBuf;
use std::time::Duration;

use fondation_remote::self_update::CURRENT_VERSION;
use fondation_update::{Channel, fetch};

pub struct UpdateArgs {
    pub check: bool,
    pub channel: String,
    pub rollback: bool,
    pub manifest_url: Option<String>,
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
        fondation_update::rollback(&exe)?;
        println!("Restored the previous fondationd at {}.", exe.display());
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
    fondation_update::install_with_rollback(&exe, &bytes, &|p| {
        fondation_update::version_health_check(p, &version)
    })?;
    println!(
        "Updated {} from {CURRENT_VERSION} to {next}.",
        exe.display()
    );
    println!(
        "The previous binary is kept as {} (fondationd update --rollback).",
        fondation_update::backup_path(&exe).display()
    );
    println!("Restart running daemons to use it, for example: fondationd service install");
    Ok(0)
}
