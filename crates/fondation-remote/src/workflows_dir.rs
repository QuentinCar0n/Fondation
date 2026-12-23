//! Folder of the workflow definitions (`workflows_labs`).

use std::path::{Path, PathBuf};

/// `FONDATION_WORKFLOWS_DIR`, else `~/.fondation/userdata/workflows`; on Windows `workflows` in the
/// daemon's data folder (`data_dir`).
pub fn workflows_dir(data_dir: &Path) -> PathBuf {
    std::env::var_os("FONDATION_WORKFLOWS_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| default_dir(data_dir))
}

fn default_dir(data_dir: &Path) -> PathBuf {
    if cfg!(windows) {
        return data_dir.join("workflows");
    }
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".fondation/userdata/workflows")
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    /// With the rest of the daemon's data (`--data-dir` too), never in the profile.
    #[test]
    fn workflows_are_in_the_data_folder_windows() {
        let data = Path::new(r"D:\fondation");
        assert_eq!(default_dir(data), data.join("workflows"));
    }
}
