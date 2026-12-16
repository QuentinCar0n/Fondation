use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct BotPaths {
    root: PathBuf,
}

impl BotPaths {
    pub fn new(root: PathBuf) -> Self {
        Self { root }
    }

    /// `FONDATION_BOTS_ROOT` quand la variable donne un chemin absolu (démon jetable du banc :
    /// ses bots restent dans son dossier de données), sinon `~/.fondation/bots`.
    pub fn default_root() -> PathBuf {
        root_from(
            std::env::var_os(BOTS_ROOT_ENV).map(PathBuf::from),
            dirs::home_dir(),
        )
    }

    /// Folder that holds one folder per bot.
    pub fn root(&self) -> &std::path::Path {
        &self.root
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

    /// Creates the bot folder tree (work/, journal/), private to the user (0700, also on a
    /// tree made by an older version). Rejects unsafe ids.
    pub fn ensure(&self, id: &str) -> std::io::Result<()> {
        if !valid_bot_id(id) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid bot id",
            ));
        }
        for dir in [self.work(id), self.journal_dir(id)] {
            private_dir_all(&dir)?;
        }
        #[cfg(unix)]
        for dir in [self.bot_dir(id), self.work(id), self.journal_dir(id)] {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))?;
        }
        Ok(())
    }
}

/// `create_dir_all` whose new folders are 0700 on Unix.
fn private_dir_all(dir: &std::path::Path) -> std::io::Result<()> {
    let mut b = std::fs::DirBuilder::new();
    b.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        b.mode(0o700);
    }
    b.create(dir)
}

/// Variable qui déplace la racine des dossiers de bots (`BotPaths::default_root`).
pub const BOTS_ROOT_ENV: &str = "FONDATION_BOTS_ROOT";

/// Racine des bots : `env` s'il est absolu, sinon `<home>/.fondation/bots` (`.` sans home).
/// Une valeur vide ou relative est ignorée.
fn root_from(env: Option<PathBuf>, home: Option<PathBuf>) -> PathBuf {
    match env.filter(|p| p.is_absolute()) {
        Some(root) => root,
        None => home
            .unwrap_or_else(|| PathBuf::from("."))
            .join(".fondation")
            .join("bots"),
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

pub fn computer_dir() -> PathBuf {
    dirs::data_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("Fondation")
}

pub fn socket_path() -> PathBuf {
    computer_dir().join("computer.sock")
}

pub fn token_path() -> PathBuf {
    computer_dir().join("computer.token")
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
    /// M15: the bot folders are private, even when an older version made them 0755.
    #[cfg(unix)]
    #[test]
    fn bot_folders_are_private() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let p = BotPaths::new(dir.path().join("bots"));
        std::fs::create_dir_all(p.work("bot_1")).unwrap();
        std::fs::set_permissions(p.bot_dir("bot_1"), std::fs::Permissions::from_mode(0o755))
            .unwrap();
        p.ensure("bot_1").unwrap();
        for d in [p.bot_dir("bot_1"), p.work("bot_1"), p.journal_dir("bot_1")] {
            let mode = std::fs::metadata(&d).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o700, "{}", d.display());
        }
    }
    #[test]
    fn rejects_unsafe_bot_ids() {
        assert!(valid_bot_id("bot_0193abc"));
        for bad in ["", "../x", "a/b", "bot_.", "bot_ x"] {
            assert!(!valid_bot_id(bad));
        }
    }

    /// `FONDATION_BOTS_ROOT` absolu remplace `~/.fondation/bots` ; vide ou relatif, il est
    /// ignoré.
    #[test]
    fn bots_root_env_overrides_only_with_an_absolute_path() {
        let home = Some(PathBuf::from("/Users/u"));
        assert_eq!(
            root_from(Some("/tmp/bench/bots".into()), home.clone()),
            PathBuf::from("/tmp/bench/bots")
        );
        for ignored in [None, Some(PathBuf::new()), Some("rel/bots".into())] {
            assert_eq!(
                root_from(ignored, home.clone()),
                PathBuf::from("/Users/u/.fondation/bots")
            );
        }
        assert_eq!(root_from(None, None), PathBuf::from("./.fondation/bots"));
    }
}
