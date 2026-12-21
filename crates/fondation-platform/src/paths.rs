//! Default data and log locations.

use std::io;
use std::path::{Path, PathBuf};

/// Unix: `~/.fondation/userdata`. Windows: `%LOCALAPPDATA%\Fondation\data`.
///
/// Windows: an error if `%LOCALAPPDATA%` and the known folder are both unavailable.
pub fn default_data_dir() -> io::Result<PathBuf> {
    #[cfg(windows)]
    {
        Ok(crate::windows::local_app_data()?
            .join("Fondation")
            .join("data"))
    }
    #[cfg(not(windows))]
    {
        Ok(dirs::home_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join(".fondation/userdata"))
    }
}

/// Where logs go for a given data dir. Windows: the `logs` sibling of a `data` dir
/// (`%LOCALAPPDATA%\Fondation\logs`), `<data_dir>\logs` for any other dir. Unix: `<data_dir>/logs`.
pub fn logs_dir(data_dir: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        if data_dir.file_name().is_some_and(|n| n == "data")
            && let Some(parent) = data_dir.parent()
        {
            return parent.join("logs");
        }
    }
    data_dir.join("logs")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::secret_file;

    #[test]
    fn data_dir_with_space_and_accent() {
        let tmp = tempfile::tempdir().unwrap();
        let data = tmp.path().join("Jean Dupont").join("Zoé").join("data");
        secret_file::ensure_private_dir(&data).unwrap();
        let file = data.join("clé secrète.json");
        secret_file::write_private(&file, b"{}").unwrap();
        assert_eq!(std::fs::read(&file).unwrap(), b"{}");
        assert!(secret_file::is_private(&file).unwrap());
        let logs = logs_dir(&data);
        assert!(logs.to_string_lossy().contains("Zoé"));
        secret_file::ensure_private_dir(&logs).unwrap();
        assert!(logs.is_dir());
    }

    #[test]
    fn default_dir_shape() {
        let d = default_data_dir().unwrap();
        if cfg!(windows) {
            assert!(d.ends_with(r"Fondation\data"));
            assert!(logs_dir(&d).ends_with(r"Fondation\logs"));
        } else {
            assert!(d.ends_with(".fondation/userdata"));
        }
    }
}
