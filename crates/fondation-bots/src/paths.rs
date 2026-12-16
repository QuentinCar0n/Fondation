use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct BotPaths {
    root: PathBuf,
}

impl BotPaths {
    pub fn new(root: PathBuf) -> Self {
        Self { root }
    }

    pub fn default_root() -> PathBuf {
        dirs::home_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join(".fondation")
            .join("bots")
    }

    pub fn bot_dir(&self, id: &str) -> PathBuf {
        self.root.join(id)
    }

    pub fn memory(&self, id: &str) -> PathBuf {
        self.bot_dir(id).join("MEMORY.md")
    }

    pub fn work(&self, id: &str) -> PathBuf {
        self.bot_dir(id).join("work")
    }

    pub fn journal_dir(&self, id: &str) -> PathBuf {
        self.bot_dir(id).join("journal")
    }

    /// Creates the bot folder tree (work/, journal/). Rejects unsafe ids.
    pub fn ensure(&self, id: &str) -> std::io::Result<()> {
        if !valid_bot_id(id) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid bot id",
            ));
        }
        std::fs::create_dir_all(self.work(id))?;
        std::fs::create_dir_all(self.journal_dir(id))
    }
}

/// `bot_` followed by 1 to 64 characters of `[A-Za-z0-9_-]`.
pub fn valid_bot_id(id: &str) -> bool {
    match id.strip_prefix("bot_") {
        Some(rest) => {
            (1..=64).contains(&rest.len())
                && rest
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        }
        None => false,
    }
}

/// The Mac app's daemon data directory (`~/Library/Application Support/Fondation`), where the
/// Computer Helper looks for `computer.sock` and `computer.token`.
pub fn computer_dir() -> PathBuf {
    dirs::data_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("Fondation")
}

/// Helper socket of the daemon that owns `data_dir`. For the Mac app's daemon this is
/// `computer_dir()/computer.sock`, the path the helper serves.
pub fn socket_path(data_dir: &Path) -> PathBuf {
    data_dir.join("computer.sock")
}

/// Helper token of the daemon that owns `data_dir`. Each daemon writes its own file, so a dev or
/// test daemon (`--data-dir` elsewhere) never overwrites the Mac app daemon's token. The token is
/// regenerated at each start, so moving it needs no migration: the Mac app's daemon keeps
/// `computer_dir()/computer.token`, the file the helper reads.
pub fn token_path(data_dir: &Path) -> PathBuf {
    data_dir.join("computer.token")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn paths_layout() {
        let p = BotPaths::new("/r".into());
        assert_eq!(p.memory("bot_1"), PathBuf::from("/r/bot_1/MEMORY.md"));
        assert_eq!(p.work("bot_1"), PathBuf::from("/r/bot_1/work"));
        assert_eq!(p.journal_dir("bot_1"), PathBuf::from("/r/bot_1/journal"));
    }
    #[test]
    fn helper_files_follow_the_data_dir() {
        let a = Path::new("/tmp/fondation-test-a");
        assert_eq!(token_path(a), a.join("computer.token"));
        assert_eq!(socket_path(a), a.join("computer.sock"));
        assert_ne!(token_path(a), token_path(&computer_dir()));
        assert_eq!(
            token_path(&computer_dir()),
            computer_dir().join("computer.token")
        );
    }
    #[test]
    fn rejects_unsafe_bot_ids() {
        assert!(valid_bot_id("bot_0193abc"));
        for bad in ["", "../x", "a/b", "bot_.", "bot_ x"] {
            assert!(!valid_bot_id(bad));
        }
    }
}
