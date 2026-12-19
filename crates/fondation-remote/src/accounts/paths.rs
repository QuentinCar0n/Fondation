//! Folder layout of the accounts and of the main provider folders.

use std::path::{Component, Path, PathBuf};

/// Where account folders and main provider folders live.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountPaths {
    pub data_dir: PathBuf,
    pub home: PathBuf,
    pub codex_home: Option<PathBuf>,
}

impl AccountPaths {
    /// Paths for a daemon on `data_dir`, with `HOME` and `CODEX_HOME` from the environment.
    pub fn from_env(data_dir: &Path) -> AccountPaths {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/"));
        let codex_home = std::env::var_os("CODEX_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from);
        AccountPaths {
            data_dir: data_dir.to_path_buf(),
            home,
            codex_home,
        }
    }

    pub fn accounts_root(&self) -> PathBuf {
        self.data_dir.join("accounts")
    }

    pub fn account_dir(&self, id: &str) -> PathBuf {
        self.accounts_root().join(id)
    }

    /// The main folder of a provider: `~/.claude`, `$CODEX_HOME` or `~/.codex`, and for the
    /// bench's replay provider `<data_dir>/replay-main`.
    pub fn main_dir(&self, provider: &str) -> PathBuf {
        match provider {
            "codex" => self
                .codex_home
                .clone()
                .unwrap_or_else(|| self.home.join(".codex")),
            "replay" => self.data_dir.join("replay-main"),
            _ => self.home.join(".claude"),
        }
    }

    /// `~/.claude.json`: the main Claude MCP servers and identity.
    pub fn main_claude_json(&self) -> PathBuf {
        self.home.join(".claude.json")
    }

    /// True only for a direct child of `accounts_root()` named `acc_*`. Compared on the path
    /// components, never by following links.
    pub fn is_managed_dir(&self, dir: &Path) -> bool {
        if dir
            .components()
            .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
        {
            return false;
        }
        let Some(parent) = dir.parent() else {
            return false;
        };
        let Some(name) = dir.file_name().and_then(|n| n.to_str()) else {
            return false;
        };
        parent == self.accounts_root() && name.starts_with("acc_") && name.len() > 4
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn managed_dirs_are_direct_acc_children_only() {
        let p = AccountPaths {
            data_dir: "/d".into(),
            home: "/h".into(),
            codex_home: None,
        };
        assert!(p.is_managed_dir(Path::new("/d/accounts/acc_1")));
        assert!(!p.is_managed_dir(Path::new("/d/accounts/acc_1/x")));
        assert!(!p.is_managed_dir(Path::new("/d/accounts/../x")));
        assert!(!p.is_managed_dir(Path::new("/d/accounts/acc_")));
        assert!(!p.is_managed_dir(Path::new("/h/.claude")));
        assert_eq!(p.main_dir("codex"), PathBuf::from("/h/.codex"));
        assert_eq!(p.main_dir("claude"), PathBuf::from("/h/.claude"));
        assert_eq!(p.main_dir("replay"), PathBuf::from("/d/replay-main"));
        assert_eq!(p.account_dir("acc_1"), PathBuf::from("/d/accounts/acc_1"));
    }
}
