//! Files only the user can read: a vault secret delivered to an agent as a file.

use std::path::PathBuf;

#[cfg(windows)]
pub(super) fn write_owner_only(
    dir: &std::path::Path,
    name: &str,
    value: &str,
) -> Result<PathBuf, String> {
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let _ = fondation_platform::secret_file::restrict(dir);
    let path = dir.join(name);
    fondation_platform::secret_file::write_private(&path, value.as_bytes())
        .map_err(|e| e.to_string())?;
    Ok(path)
}

#[cfg(unix)]
pub(super) fn write_owner_only(
    dir: &std::path::Path,
    name: &str,
    value: &str,
) -> Result<PathBuf, String> {
    use std::io::Write;
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    let path = dir.join(name);
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(&path).map_err(|e| e.to_string())?;
    f.write_all(value.as_bytes()).map_err(|e| e.to_string())?;
    Ok(path)
}
