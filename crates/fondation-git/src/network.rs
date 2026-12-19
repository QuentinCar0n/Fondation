//! Limits for git commands that talk to a remote.

use std::process::Command;

/// Bounds a git command that talks to a remote (push, pull, fetch, clone). Without it a dead
/// network or a silent server left the request hanging with no end: the transfer now stops after
/// 60 s under 1 KB/s, SSH gives up on an unreachable or silent host, and git never waits for a
/// password prompt nobody can answer. A user's own `GIT_SSH_COMMAND` is kept.
pub fn bound_network(cmd: &mut Command) -> &mut Command {
    cmd.env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_HTTP_LOW_SPEED_LIMIT", "1000")
        .env("GIT_HTTP_LOW_SPEED_TIME", "60");
    if std::env::var_os("GIT_SSH_COMMAND").is_none() && std::env::var_os("GIT_SSH").is_none() {
        cmd.env(
        "GIT_SSH_COMMAND",
        "ssh -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o BatchMode=yes",
    );
    }
    cmd
}

#[cfg(test)]
mod tests {
    use crate::GitService;
    use std::fs;
    use std::path::Path;
    use std::process::Command;

    fn git(dir: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args([
                "-c",
                "user.email=test@fondation.dev",
                "-c",
                "user.name=Fondation",
                "-c",
                "commit.gpgsign=false",
            ])
            .args(args)
            .output()
            .unwrap();
        assert!(
            ok.status.success(),
            "{}",
            String::from_utf8_lossy(&ok.stderr)
        );
    }

    #[test]
    fn bound_network_sets_stall_limits_and_no_prompt() {
        let mut cmd = Command::new("git");
        super::bound_network(&mut cmd);
        let envs: Vec<_> = cmd
            .get_envs()
            .filter_map(|(k, v)| Some((k.to_str()?.to_string(), v?.to_str()?.to_string())))
            .collect();
        assert!(envs.contains(&("GIT_TERMINAL_PROMPT".into(), "0".into())));
        assert!(envs.contains(&("GIT_HTTP_LOW_SPEED_TIME".into(), "60".into())));
    }

    #[test]
    fn diff_against_refuses_an_option_as_the_base() {
        let dir = tempfile::tempdir().unwrap();
        let repo = dir.path().join("repo");
        fs::create_dir_all(&repo).unwrap();
        git(&repo, &["init", "-b", "main"]);
        fs::write(repo.join("a.txt"), "x\n").unwrap();
        git(&repo, &["add", "."]);
        git(&repo, &["commit", "-m", "init"]);
        let target = dir.path().join("overwritten.txt");
        let base = format!("--output={}", target.display());
        assert!(GitService::default().diff_against(&repo, &base).is_err());
        assert!(!target.exists());
        assert!(GitService::default().diff_against(&repo, "HEAD").is_ok());
    }
}
