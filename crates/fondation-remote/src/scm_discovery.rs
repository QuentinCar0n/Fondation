//! Source control discovery (T3 parity, mobile "Source control & issues"): which hosting CLIs the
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
    pub probe: &'static str,
    pub hint: &'static str,
}

pub const HOSTS: &[HostDef] = &[
    HostDef {
        kind: "github",
        label: "GitHub",
        probe: "gh --version | head -1 && gh auth status 2>&1 | grep -m1 -i 'logged in'",
        hint: "Install the GitHub CLI (`brew install gh`), then run `gh auth login`.",
    },
    HostDef {
        kind: "origin",
        label: "Cursor Origin",
        probe: "origin --version",
        hint: "Install the Origin CLI with `curl -fsSL https://downloads.cursor.com/origin/install.sh | sh`, then run `origin auth login`.",
    },
    HostDef {
        kind: "gitlab",
        label: "GitLab",
        probe: "glab --version | head -1",
        hint: "Install the GitLab command-line tool (`glab`) from https://gitlab.com/gitlab-org/cli or your package manager (for example `brew install glab`).",
    },
    HostDef {
        kind: "gitcafe",
        label: "GitCafe",
        probe: "cafe --version",
        hint: "Install the GitCafe CLI with `bun install -g @gitcafe/cli`, then run `cafe auth login --host https://git.cafe/api`.",
    },
    HostDef {
        kind: "forgejo",
        label: "Forgejo / Gitea",
        probe: "fj --version || gt --version",
        hint: "Install `fj` 0.6 or later from https://codeberg.org/forgejo-contrib/forgejo-cli and run `fj --host <server-url> auth add-token`, or install `gt` 2.0 or later from https://gitea.com/gitea/cli and run `gt auth login --host <server-url>` for each Forgejo or Gitea server.",
    },
    HostDef {
        kind: "bitbucket",
        label: "Bitbucket",
        probe: "bb --version",
        hint: "Install a Bitbucket CLI and sign in, or set an app password on the server.",
    },
    HostDef {
        kind: "azure",
        label: "Azure DevOps",
        probe: "az --version 2>/dev/null | head -1",
        hint: "Install the Azure CLI (`brew install azure-cli`) and the azure-devops extension, then run `az login`.",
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

/// Turns a probe's output into the row T3 shows: version on the right, account or hint below.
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
        format!("Not available on this server: {}", def.hint)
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
    // Le shell de connexion remet le PATH système devant : on replace d'abord celui du démon,
    // pour sonder le même binaire que `find_binary` (et jamais un autre `gh` que celui servi).
    let daemon_path = std::env::var("PATH").unwrap_or_default();
    let run = tokio::process::Command::new("/bin/sh")
        .arg("-lc")
        .arg(format!(
            "PATH=\"$FONDATION_DAEMON_PATH:$PATH\"; export PATH; {}",
            def.probe
        ))
        .env("FONDATION_DAEMON_PATH", daemon_path)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output();
    match tokio::time::timeout(Duration::from_secs(5), run).await {
        Ok(Ok(out)) => summarize(
            def,
            out.status.success(),
            &String::from_utf8_lossy(&out.stdout),
        ),
        _ => summarize(def, false, ""),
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
