//! Host check for the preview browser (T3 `PreviewBrowserHost`).
//!
//! T3's server drives Playwright's `chrome-headless-shell` for browser previews. When that browser
//! cannot start, T3 sends a `hostSetup` message `{ need, command }` and the phone shows the state with
//! a "Copy <command>" row. Fondation checks the same dependency on the daemon host:
//!
//! - `browser`: no `chrome-headless-shell` in the Playwright cache (or the configured path is missing);
//! - `sandbox`: Linux with AppArmor `apparmor_restrict_unprivileged_userns = 1` (Ubuntu 23.10+);
//! - `libraries`: Linux and `ldd` reports shared libraries that are `not found`.
//!
//! The daemon only reports the command. Nothing is installed automatically.
//! Test setting: `FONDATION_PREVIEW_BROWSER=<path>` points the check at an explicit executable, so a
//! path that does not exist simulates a host without the browser.

use std::path::{Path, PathBuf};

use axum::routing::get;
use axum::{Json, Router};
use serde::Serialize;

pub const BROWSER_COMMAND: &str = "npx playwright install chromium-headless-shell";
pub const LIBRARIES_COMMAND: &str = "sudo npx playwright install-deps chromium-headless-shell";
pub const SANDBOX_COMMAND: &str = "sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0";

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct PreviewHostStatus {
    pub ready: bool,
    /// "browser" | "sandbox" | "libraries" when not ready.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub need: Option<String>,
    /// Command to run once on the host. Shown with a Copy row, never run by Fondation.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub browser: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub libraries: Vec<String>,
}

/// Everything the check reads from the host, so tests can describe a host without touching it.
pub struct HostProbe {
    pub os: &'static str,
    pub home: Option<PathBuf>,
    /// `FONDATION_PREVIEW_BROWSER`
    pub browser_override: Option<PathBuf>,
    /// `PLAYWRIGHT_BROWSERS_PATH`
    pub browsers_path: Option<PathBuf>,
    /// Contents of `/proc/sys/kernel/apparmor_restrict_unprivileged_userns`, if readable.
    pub userns_restricted: Option<String>,
    /// `ldd <executable>` output.
    pub ldd: Box<dyn Fn(&Path) -> String + Send>,
}

impl HostProbe {
    pub fn from_host() -> Self {
        HostProbe {
            os: std::env::consts::OS,
            home: std::env::var_os("HOME").map(PathBuf::from),
            browser_override: std::env::var_os("FONDATION_PREVIEW_BROWSER")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from),
            browsers_path: std::env::var_os("PLAYWRIGHT_BROWSERS_PATH")
                .filter(|v| !v.is_empty() && v != "0")
                .map(PathBuf::from),
            userns_restricted: std::fs::read_to_string(
                "/proc/sys/kernel/apparmor_restrict_unprivileged_userns",
            )
            .ok(),
            ldd: Box::new(|exe| {
                std::process::Command::new("ldd")
                    .arg(exe)
                    .stdin(std::process::Stdio::null())
                    .output()
                    .map(|o| {
                        let mut s = String::from_utf8_lossy(&o.stdout).into_owned();
                        s.push_str(&String::from_utf8_lossy(&o.stderr));
                        s
                    })
                    .unwrap_or_default()
            }),
        }
    }
}

fn cache_dir(p: &HostProbe) -> Option<PathBuf> {
    if let Some(b) = &p.browsers_path {
        return Some(b.clone());
    }
    let home = p.home.as_ref()?;
    Some(match p.os {
        "macos" => home.join("Library/Caches/ms-playwright"),
        _ => home.join(".cache/ms-playwright"),
    })
}

/// Newest `chromium_headless_shell-<rev>/chrome-headless-shell-*/chrome-headless-shell` in the cache.
pub fn find_headless_shell(p: &HostProbe) -> Option<PathBuf> {
    let dir = cache_dir(p)?;
    let mut revs: Vec<(u64, PathBuf)> = std::fs::read_dir(&dir)
        .ok()?
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            let rev = name
                .strip_prefix("chromium_headless_shell-")?
                .parse::<u64>()
                .ok()?;
            Some((rev, e.path()))
        })
        .collect();
    revs.sort_by_key(|r| std::cmp::Reverse(r.0));
    for (_, rev_dir) in revs {
        let Ok(platforms) = std::fs::read_dir(&rev_dir) else {
            continue;
        };
        for plat in platforms.flatten() {
            let exe = plat.path().join("chrome-headless-shell");
            if exe.is_file() {
                return Some(exe);
            }
        }
    }
    None
}

fn missing(need: &str, command: &str, message: &str) -> PreviewHostStatus {
    PreviewHostStatus {
        ready: false,
        need: Some(need.into()),
        command: Some(command.into()),
        message: Some(message.into()),
        browser: None,
        libraries: vec![],
    }
}

pub fn diagnose(p: &HostProbe) -> PreviewHostStatus {
    let exe = match &p.browser_override {
        Some(path) => path.is_file().then(|| path.clone()),
        None => find_headless_shell(p),
    };
    let Some(exe) = exe else {
        return missing(
            "browser",
            BROWSER_COMMAND,
            "This server's host has no browser for previews. Run this once on the host, then try again:",
        );
    };
    if p.os == "linux" {
        if p.userns_restricted.as_deref().map(str::trim) == Some("1") {
            let mut s = missing(
                "sandbox",
                SANDBOX_COMMAND,
                "This server's host blocks the sandbox its browser runs in. Run this once on the host, then try again:",
            );
            s.browser = Some(exe.display().to_string());
            return s;
        }
        let libs: Vec<String> = (p.ldd)(&exe)
            .lines()
            .filter_map(|l| {
                let l = l.trim();
                l.strip_suffix("=> not found").map(|n| n.trim().to_string())
            })
            .collect();
        if !libs.is_empty() {
            let mut s = missing(
                "libraries",
                LIBRARIES_COMMAND,
                "This server's host is missing libraries its browser needs. Run this once on the host, then try again:",
            );
            s.browser = Some(exe.display().to_string());
            s.libraries = libs;
            return s;
        }
    }
    PreviewHostStatus {
        ready: true,
        need: None,
        command: None,
        message: None,
        browser: Some(exe.display().to_string()),
        libraries: vec![],
    }
}

async fn api_host() -> Json<PreviewHostStatus> {
    let status = tokio::task::spawn_blocking(|| diagnose(&HostProbe::from_host()))
        .await
        .unwrap_or_else(|_| {
            missing(
                "browser",
                BROWSER_COMMAND,
                "Could not check the preview browser.",
            )
        });
    Json(status)
}

pub fn preview_host_router<S: Clone + Send + Sync + 'static>() -> Router<S> {
    Router::new().route("/api/preview-host", get(api_host))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn probe(os: &'static str, home: &Path) -> HostProbe {
        HostProbe {
            os,
            home: Some(home.to_path_buf()),
            browser_override: None,
            browsers_path: None,
            userns_restricted: None,
            ldd: Box::new(|_| String::new()),
        }
    }

    fn install_shell(cache: &Path, rev: u32, plat: &str) -> PathBuf {
        let dir = cache
            .join(format!("chromium_headless_shell-{rev}"))
            .join(plat);
        std::fs::create_dir_all(&dir).unwrap();
        let exe = dir.join("chrome-headless-shell");
        std::fs::write(&exe, b"#!/bin/sh\n").unwrap();
        exe
    }

    #[test]
    fn missing_browser_returns_install_command() {
        let home = tempfile::tempdir().unwrap();
        let s = diagnose(&probe("macos", home.path()));
        assert!(!s.ready);
        assert_eq!(s.need.as_deref(), Some("browser"));
        assert_eq!(s.command.as_deref(), Some(BROWSER_COMMAND));
        let json = serde_json::to_value(&s).unwrap();
        assert_eq!(json["need"], "browser");
        assert!(json.get("libraries").is_none());
    }

    #[test]
    fn override_path_that_does_not_exist_simulates_absence() {
        let home = tempfile::tempdir().unwrap();
        install_shell(
            &home.path().join("Library/Caches/ms-playwright"),
            1208,
            "chrome-headless-shell-mac-arm64",
        );
        let mut p = probe("macos", home.path());
        p.browser_override = Some(home.path().join("nope/chrome-headless-shell"));
        assert_eq!(diagnose(&p).need.as_deref(), Some("browser"));
    }

    #[test]
    fn finds_newest_headless_shell_in_playwright_cache() {
        let home = tempfile::tempdir().unwrap();
        let cache = home.path().join("Library/Caches/ms-playwright");
        install_shell(&cache, 1194, "chrome-headless-shell-mac-arm64");
        let newest = install_shell(&cache, 1255, "chrome-headless-shell-mac-arm64");
        let s = diagnose(&probe("macos", home.path()));
        assert!(s.ready);
        assert_eq!(s.browser.as_deref(), Some(newest.to_str().unwrap()));
        assert!(s.command.is_none());
    }

    #[test]
    fn linux_apparmor_restriction_needs_sandbox_command() {
        let home = tempfile::tempdir().unwrap();
        install_shell(
            &home.path().join(".cache/ms-playwright"),
            1255,
            "chrome-headless-shell-linux64",
        );
        let mut p = probe("linux", home.path());
        p.userns_restricted = Some("1\n".into());
        let s = diagnose(&p);
        assert_eq!(s.need.as_deref(), Some("sandbox"));
        assert_eq!(s.command.as_deref(), Some(SANDBOX_COMMAND));
    }

    #[test]
    fn linux_missing_libraries_are_listed() {
        let home = tempfile::tempdir().unwrap();
        install_shell(
            &home.path().join(".cache/ms-playwright"),
            1255,
            "chrome-headless-shell-linux64",
        );
        let mut p = probe("linux", home.path());
        p.userns_restricted = Some("0".into());
        p.ldd = Box::new(|_| {
            "\tlinux-vdso.so.1 (0x0)\n\tlibnss3.so => not found\n\tlibgbm.so.1 => not found\n\tlibc.so.6 => /lib/libc.so.6\n".into()
        });
        let s = diagnose(&p);
        assert_eq!(s.need.as_deref(), Some("libraries"));
        assert_eq!(s.command.as_deref(), Some(LIBRARIES_COMMAND));
        assert_eq!(
            s.libraries,
            vec!["libnss3.so".to_string(), "libgbm.so.1".to_string()]
        );
    }
}
