//! The configuration of Claude is a file: one per run, in a folder of the daemon that only this
//! user can read. It goes away with the process that reads it.

use std::io::{self, Write};
use std::path::{Path, PathBuf};

use parking_lot::RwLock;
use serde_json::Value;

const FOLDER: &str = "claude-runs";
const PREFIX: &str = "mcp-";
const SUFFIX: &str = ".json";

/// The folder of the running daemon. None outside of a daemon (tests, tools).
static RUNS: RwLock<Option<PathBuf>> = RwLock::new(None);

/// The folder of the daemon that owns `data_dir`. Absolute: Claude runs in the project.
pub fn folder(data_dir: &Path) -> PathBuf {
    data_dir
        .canonicalize()
        .or_else(|_| std::path::absolute(data_dir))
        .unwrap_or_else(|_| data_dir.to_path_buf())
        .join(FOLDER)
}

/// Called once by the daemon at its start, with the lock of `data_dir` held: from here the files
/// go to its folder, and those an earlier run left there are removed.
pub fn claim(data_dir: &Path) {
    let folder = folder(data_dir);
    sweep(&folder);
    *RUNS.write() = Some(folder);
}

/// Called when the daemon stops.
pub fn clear() {
    if let Some(folder) = RUNS.read().as_deref() {
        sweep(folder);
    }
}

/// Removes the files this module wrote in `folder`, and nothing else.
fn sweep(folder: &Path) {
    let Ok(entries) = std::fs::read_dir(folder) else {
        return;
    };
    let mut removed = 0usize;
    for entry in entries.flatten() {
        let ours = entry.file_name().to_str().is_some_and(is_ours)
            && entry.file_type().is_ok_and(|t| t.is_file());
        if ours && std::fs::remove_file(entry.path()).is_ok() {
            removed += 1;
        }
    }
    if removed > 0 {
        tracing::info!(count = removed, "claude_config_files_removed");
    }
}

/// `mcp-<32 hexadecimal digits>.json`.
fn is_ours(name: &str) -> bool {
    name.strip_prefix(PREFIX)
        .and_then(|n| n.strip_suffix(SUFFIX))
        .is_some_and(|id| {
            id.len() == 32
                && id
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        })
}

/// The file of one run. Dropping it removes it.
pub struct ClaudeConfigFile(PathBuf);

impl ClaudeConfigFile {
    pub fn write(config: &Value) -> io::Result<Self> {
        let folder = RUNS
            .read()
            .clone()
            .unwrap_or_else(|| std::env::temp_dir().join(FOLDER));
        Self::write_in(&folder, config)
    }

    fn write_in(folder: &Path, config: &Value) -> io::Result<Self> {
        private_folder(folder)?;
        let id = uuid::Uuid::new_v4().simple();
        let path = folder.join(format!("{PREFIX}{id}{SUFFIX}"));
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&path)?;
        // From here a failed write removes the file too.
        let own = Self(path);
        file.write_all(config.to_string().as_bytes())?;
        Ok(own)
    }

    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for ClaudeConfigFile {
    fn drop(&mut self) {
        if let Err(e) = std::fs::remove_file(&self.0)
            && e.kind() != io::ErrorKind::NotFound
        {
            tracing::warn!(error = %e, "claude_config_file_not_removed");
        }
    }
}

/// Makes `folder`, or checks that it is a real folder of this user, closed to everyone else.
fn private_folder(folder: &Path) -> io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    match builder.create(folder) {
        Err(e) if e.kind() != io::ErrorKind::AlreadyExists => return Err(e),
        _ => {}
    }
    if !std::fs::symlink_metadata(folder)?.is_dir() {
        return Err(io::Error::other("the folder of Claude's runs is no folder"));
    }
    // Refused by the system when the folder belongs to someone else.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn temp() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fu-runs-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir(&dir).unwrap();
        dir
    }

    #[test]
    fn only_this_user_reads_a_file_and_it_goes_with_its_owner() {
        let dir = temp();
        let folder = dir.join("runs");
        std::fs::create_dir(&folder).unwrap();
        std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(0o755)).unwrap();
        let file = ClaudeConfigFile::write_in(&folder, &serde_json::json!({ "a": 1 })).unwrap();
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
        assert_eq!((mode(file.path()), mode(&folder)), (0o600, 0o700));
        assert_eq!(std::fs::read_to_string(file.path()).unwrap(), r#"{"a":1}"#);
        let path = file.path().to_path_buf();
        drop(file);
        assert!(!path.exists());

        // A link to a folder elsewhere is refused.
        let link = dir.join("link");
        std::os::unix::fs::symlink(&folder, &link).unwrap();
        assert!(ClaudeConfigFile::write_in(&link, &Value::Null).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_sweep_removes_only_our_files() {
        let dir = temp();
        let id = "0123456789abcdef0123456789abcdef";
        let ours = format!("mcp-{id}.json");
        let others = [
            "mcp-notes.json".to_string(),
            // Another number: on a Mac, names that differ only by their capitals are one file.
            format!("mcp-{}.json", id.replace('0', "2").to_uppercase()),
            format!("mcp-{id}.json.bak"),
            format!("{id}.json"),
        ];
        for name in others.iter().chain([&ours]) {
            std::fs::write(dir.join(name), "{}").unwrap();
        }
        let folder = format!("mcp-{}.json", id.replace('0', "1"));
        std::fs::create_dir(dir.join(&folder)).unwrap();
        sweep(&dir);
        assert!(!dir.join(ours).exists());
        for name in others.iter().chain([&folder]) {
            assert!(dir.join(name).exists(), "{name}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }
}
