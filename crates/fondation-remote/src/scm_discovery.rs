//! Source control discovery: which hosting CLIs the
//! server machine has, their version and signed-in account, for clients that cannot probe the
//! machine themselves (iOS). Read only: it runs `--version` / `auth status` style probes, never a
//! sign-in. Which providers the project pickers offer stays in the KV store (`settings.offerHost.*`).

use std::process::Stdio;
use std::time::Duration;

use axum::routing::get;
use axum::{Json, Router};
use serde::Serialize;

/// One hosting integration, with the probe the Mac settings page also uses.
pub struct HostDef {
    pub kind: &'static str,
    pub label: &'static str,
    #[cfg_attr(windows, allow(dead_code))]
    pub probe: &'static str,
    /// The CLIs of the host, tried in this order (the Windows probe).
    #[cfg_attr(not(windows), allow(dead_code))]
    pub clis: &'static [&'static str],
    pub hint: &'static str,
    /// The install hint on Windows, when it differs (winget instead of brew).
    #[cfg_attr(not(windows), allow(dead_code))]
    pub windows_hint: Option<&'static str>,
}

impl HostDef {
    /// The install hint for this platform.
    pub fn install_hint(&self) -> &'static str {
        #[cfg(windows)]
        if let Some(h) = self.windows_hint {
            return h;
        }
        self.hint
    }
}

pub const HOSTS: &[HostDef] = &[
    HostDef {
        kind: "github",
        label: "GitHub",
        probe: "gh --version | head -1 && gh auth status 2>&1 | grep -m1 -i 'logged in'",
        clis: &["gh"],
        hint: "Install the GitHub CLI (`brew install gh`), then run `gh auth login`.",
        windows_hint: Some(
            "Install the GitHub CLI (`winget install GitHub.cli`), then run `gh auth login`.",
        ),
    },
    HostDef {
        kind: "origin",
        label: "Cursor Origin",
        probe: "origin --version",
        clis: &["origin"],
        hint: "Install the Origin CLI with `curl -fsSL https://downloads.cursor.com/origin/install.sh | sh`, then run `origin auth login`.",
        windows_hint: Some(
            "Install the Origin CLI (its install script is for macOS and Linux), then run `origin auth login`.",
        ),
    },
    HostDef {
        kind: "gitlab",
        label: "GitLab",
        probe: "glab --version | head -1",
        clis: &["glab"],
        hint: "Install the GitLab command-line tool (`glab`) from https://gitlab.com/gitlab-org/cli or your package manager (for example `brew install glab`).",
        windows_hint: Some(
            "Install the GitLab command-line tool (`glab`) from https://gitlab.com/gitlab-org/cli (for example `winget install GLab.GLab`).",
        ),
    },
    HostDef {
        kind: "gitcafe",
        label: "GitCafe",
        probe: "cafe --version",
        clis: &["cafe"],
        hint: "Install the GitCafe CLI with `bun install -g @gitcafe/cli`, then run `cafe auth login --host https://git.cafe/api`.",
        windows_hint: None,
    },
    HostDef {
        kind: "forgejo",
        label: "Forgejo / Gitea",
        probe: "fj --version || gt --version",
        clis: &["fj", "gt"],
        hint: "Install `fj` 0.6 or later from https://codeberg.org/forgejo-contrib/forgejo-cli and run `fj --host <server-url> auth add-token`, or install `gt` 2.0 or later from https://gitea.com/gitea/cli and run `gt auth login --host <server-url>` for each Forgejo or Gitea server.",
        windows_hint: None,
    },
    HostDef {
        kind: "bitbucket",
        label: "Bitbucket",
        probe: "bb --version",
        clis: &["bb"],
        hint: "Install a Bitbucket CLI and sign in, or set an app password on the server.",
        windows_hint: None,
    },
    HostDef {
        kind: "azure",
        label: "Azure DevOps",
        probe: "az --version 2>/dev/null | head -1",
        clis: &["az"],
        hint: "Install the Azure CLI (`brew install azure-cli`) and the azure-devops extension, then run `az login`.",
        windows_hint: Some(
            "Install the Azure CLI (`winget install Microsoft.AzureCLI`) and the azure-devops extension, then run `az login`.",
        ),
    },
];

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct HostStatus {
    pub kind: String,
    pub label: String,
    pub available: bool,
    pub version: Option<String>,
    pub account: Option<String>,
    pub summary: String,
}

/// Turns a probe's output into the row the app shows: version on the right, account or hint below.
pub fn summarize(def: &HostDef, ok: bool, output: &str) -> HostStatus {
    let lines: Vec<&str> = output
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    let available = ok && !lines.is_empty();
    let version = available.then(|| lines[0].to_string());
    let account = lines.iter().skip(1).find_map(|l| {
        let lower = l.to_lowercase();
        let at = lower.find("logged in to")?;
        let rest = &l[at..];
        rest.split(" account ")
            .nth(1)
            .map(|a| a.split_whitespace().next().unwrap_or(a).to_string())
    });
    let summary = if !available {
        format!("Not available on this server: {}", def.install_hint())
    } else if let Some(a) = &account {
        format!("Authenticated as {a}")
    } else {
        "Available".to_string()
    };
    HostStatus {
        kind: def.kind.into(),
        label: def.label.into(),
        available,
        version,
        account,
        summary,
    }
}

async fn probe(def: &'static HostDef) -> HostStatus {
    let mut cmd = probe_command(def);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    // Windows: in a process tree, killed whole past the limit (when `_tree` drops).
    #[cfg(windows)]
    cmd.kill_on_drop(true);
    let Ok((child, _tree)) = fondation_platform::shell::spawn_script_tokio(&mut cmd) else {
        return summarize(def, false, "");
    };
    match tokio::time::timeout(Duration::from_secs(5), child.wait_with_output()).await {
        Ok(Ok(out)) => summarize(
            def,
            out.status.success(),
            &String::from_utf8_lossy(&out.stdout),
        ),
        _ => summarize(def, false, ""),
    }
}

/// The probe of `def` in a login `sh`.
#[cfg(not(windows))]
fn probe_command(def: &HostDef) -> tokio::process::Command {
    // Le shell de connexion remet le PATH système devant : on replace d'abord celui du démon,
    // pour sonder le même binaire que `find_binary` (et jamais un autre `gh` que celui servi).
    let daemon_path = std::env::var("PATH").unwrap_or_default();
    let mut cmd = tokio::process::Command::new("/bin/sh");
    cmd.arg("-lc")
        .arg(format!(
            "PATH=\"$FONDATION_DAEMON_PATH:$PATH\"; export PATH; {}",
            def.probe
        ))
        .env("FONDATION_DAEMON_PATH", daemon_path);
    cmd
}

/// The probe of `def` in PowerShell, with the daemon's PATH: the output of the `sh` probe.
#[cfg(windows)]
fn probe_command(def: &HostDef) -> tokio::process::Command {
    fondation_platform::shell::script_command(&windows_probe(def)).into()
}

/// `$v` holds the output of the first CLI of the host whose `--version` succeeds (exit 1 when
/// none does); then the lines the `sh` probe prints. The output of `gh auth status` is read to its
/// end: `Select-Object -First 1` stops the program, which then counts as failed. Its own exit code
/// does not count, as before a pipe in `sh` (another account may be signed out).
#[cfg(windows)]
fn windows_probe(def: &HostDef) -> String {
    let clis = def
        .clis
        .iter()
        .map(|c| format!("'{c}'"))
        .collect::<Vec<_>>()
        .join(",");
    let version = format!(
        "$v = @(); foreach ($c in @({clis})) {{ $v = @(& $c --version 2>$null); \
         if ($LASTEXITCODE -eq 0 -and $v.Count) {{ break }} }}; if (-not $v.Count) {{ exit 1 }}"
    );
    match def.kind {
        "github" => format!(
            "{version}; $a = @(gh auth status 2>&1 | ForEach-Object {{ \"$_\" }} | \
             Select-String -Pattern 'logged in'); \
             if (-not $a.Count) {{ exit 1 }}; $global:LASTEXITCODE = 0; $v[0]; $a[0].Line"
        ),
        "gitlab" | "azure" => format!("{version}; $v[0]"),
        _ => format!("{version}; $v"),
    }
}

async fn api_discovery() -> Json<serde_json::Value> {
    let rows = futures_join(HOSTS.iter().map(probe)).await;
    Json(serde_json::json!({
        "source_control_providers": rows,
        "issue_trackers": [
            { "kind": "linear", "label": "Linear", "summary": "Links issues to threads." },
            { "kind": "jira", "label": "Jira", "summary": "Links issues to threads." }
        ]
    }))
}

async fn futures_join<F: std::future::Future<Output = HostStatus> + Send + 'static>(
    it: impl Iterator<Item = F>,
) -> Vec<HostStatus> {
    let handles: Vec<_> = it.map(tokio::spawn).collect();
    let mut out = Vec::with_capacity(handles.len());
    for h in handles {
        if let Ok(v) = h.await {
            out.push(v);
        }
    }
    out
}

pub fn scm_discovery_router() -> Router {
    Router::new().route("/api/source-control/discovery", get(api_discovery))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Windows probes run in PowerShell: version and account of `gh`, the second CLI of
    /// Forgejo when the first fails, nothing for a missing CLI.
    #[cfg(windows)]
    #[tokio::test]
    async fn probes_run_in_powershell_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let bin = tmp.path().join("Jean Dupont");
        std::fs::create_dir_all(&bin).unwrap();
        let gh = "@echo off\r\nif \"%~1\"==\"--version\" goto v\r\necho github.com 1>&2\r\n\
                  echo   - Logged in to github.com account octo (keyring) 1>&2\r\n\
                  ping -n 2 127.0.0.1 >nul\r\nexit /b 1\r\n\
                  :v\r\necho gh version 2.80.0 (2025-01-01)\r\necho https://github.com/cli\r\n";
        std::fs::write(bin.join("gh.cmd"), gh).unwrap();
        std::fs::write(bin.join("fj.cmd"), "@exit /b 2\r\n").unwrap();
        std::fs::write(bin.join("gt.cmd"), "@echo gt version 2.1\r\n").unwrap();
        let system = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
        let path = format!(
            r"{};{system}\System32;{system}\System32\WindowsPowerShell\v1.0",
            bin.display()
        );
        let run = |def: &'static HostDef| {
            let mut cmd = probe_command(def);
            cmd.env("PATH", &path).stdin(Stdio::null());
            async move {
                let out = cmd.output().await.unwrap();
                summarize(
                    def,
                    out.status.success(),
                    &String::from_utf8_lossy(&out.stdout),
                )
            }
        };
        let github = run(&HOSTS[0]).await;
        assert!(github.available, "{github:?}");
        assert_eq!(
            github.version.as_deref(),
            Some("gh version 2.80.0 (2025-01-01)")
        );
        assert_eq!(github.account.as_deref(), Some("octo"));
        let forgejo = run(&HOSTS[4]).await;
        assert_eq!(
            forgejo.version.as_deref(),
            Some("gt version 2.1"),
            "{forgejo:?}"
        );
        let gitlab = run(&HOSTS[2]).await;
        assert!(!gitlab.available, "{gitlab:?}");
    }

    /// Every host names its CLIs; on Windows the probe tries them and the hints never say brew.
    #[test]
    fn every_host_names_its_clis_and_a_hint_for_this_platform() {
        for def in HOSTS {
            assert!(!def.clis.is_empty(), "{}", def.kind);
            #[cfg(windows)]
            {
                assert!(!def.install_hint().contains("brew"), "{}", def.kind);
                let probe = windows_probe(def);
                assert!(
                    def.clis.iter().all(|c| probe.contains(&format!("'{c}'"))),
                    "{probe}"
                );
            }
            #[cfg(not(windows))]
            assert_eq!(def.install_hint(), def.hint);
        }
        #[cfg(windows)]
        assert!(
            HOSTS[0]
                .install_hint()
                .contains("winget install GitHub.cli")
        );
    }

    #[test]
    fn missing_cli_shows_install_hint() {
        let s = summarize(&HOSTS[2], false, "");
        assert!(!s.available);
        assert!(
            s.summary
                .starts_with("Not available on this server: Install the GitLab")
        );
    }

    #[test]
    fn github_reads_version_and_account() {
        let out =
            "gh version 2.80.0 (2025-10-01)\n  ✓ Logged in to github.com account octo (keyring)\n";
        let s = summarize(&HOSTS[0], true, out);
        assert!(s.available);
        assert_eq!(s.version.as_deref(), Some("gh version 2.80.0 (2025-10-01)"));
        assert_eq!(s.account.as_deref(), Some("octo"));
        assert_eq!(s.summary, "Authenticated as octo");
    }
}
